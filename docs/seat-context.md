# 席位上下文（D047 P1–P4）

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

**代表席位（D049）**：`config.seatContextRepresentative`，默认 `"lowest-live"`，即编号最小的存活席位；也可以写席位号，该席存活时用它，否则退回 `lowest-live`（计 `representativeFallback`）。存活指该席**在线**（连接未断，P3）、英雄表存在、`IsDead` 不为真、`Health` 大于 0（原版单位那一席倒地时 `hack/down.lua` 把 `Health` 设为 0）。没有存活席位时用原版单位的英雄表。CLI：`seatctx representative lowest-live|<seat>`。

**席位就绪与原版初始化**：只有具备原版每英雄字段的英雄表才会被切成“那个英雄”。字段是 `Traits`、`TraitDictionary`、`HeroTraitValuesCache`（`PreCacheTraitValues` 的每个键都要有表，`HeroData.lua:261`），以及 `SetupHeroObject` 每房设置的 `InvulnerableFlags`、`UntargetableFlags`、`ImmuneToForceFlags`、`PhasingFlags`。模式为 `on` 时，每个绑定的访客席位英雄在每次进房（`SessionState.MapLoads` 变化）后的第一步，在**它自己的上下文里**执行原版 `SetupHeroObject` 与 `StartRoom` 的全部每英雄段（P2，逐段见 §9.2）。初始化失败（计 `seatSetupError`，同一房间不重试）或字段仍缺，该席就不切换（计 `seatNotReady`，状态里列出缺的字段），它的命中走今天的路径（`seat_scope`、`guest_splash` 照常生效）。

来历：p1 实机 run2（2026-12-01 22:35:55）。上下文把一个没有原版初始化的访客英雄表切成“那个英雄”，引擎 `OnHit` 进入原版 `CheckOnDamagedPowers`，读到 `HeroTraitValuesCache.AddSummonWeaponsToTraits` 为 nil，`PowersLogic.lua:136 ipairs(nil)`，原版 `resume` 断言，引擎停在报错界面。回归：`tests/seat_context.lua` 第 2a 段。

**静止值（P3）**：任务之间（H2T 自己的 `Game:Step`、原版每帧的 `update` 在这时运行）`CurrentRun.Hero` 是**代表席位**的英雄表（模式 `on`；`off` 时是原版单位的英雄表）。H2T 自身不再按静止值识别任何席位，一律用访问器（第 10 节）。

**守卫**：C/D 类入口白名单，见第 10.3 节；存档守卫见第 10.4 节。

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

实机（dual，F_Combat01，两席 `god lock`，`dual hurt` + 探针 `grant 2 ZeusWeaponBoon` + bots 两席清场；脚本 `tools/seatctx/live.ps1`，已随双实例拓扑删除（D062-2）；off 与 on 之间用 `seatctx on` + `dual reset` 切换）。run4，提交 af525c9：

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
| 访客隔离（D040，`dual fingerprint` 访客端） | `viewLocalForeign=0`，`gatePersist=0 gatePlatform=0 gateRejected=0`，`viewSendRefused=none` | 同左 | — |
| 真实存档目录 | `isolation.py compare` exit 0（前后各一次快照，覆盖两场） | | |

run2 的 on 场崩溃与修复见第 2 节“席位就绪”。四轮视频：`videos/p1-20261201-224000.mp4`、`-224001`（run2，on 场崩溃）、`-224750`、`-224751`（run3）、`-225209`（run4 off）、`-225153`（run4 on）。

## 8. 仍假设“席 1 / 静止值即首席”的位置

P3 已全部消除（第 10 节）。`grep` 读回见第 10.6 节。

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
| `CombatLogic.lua` 的文件级无敌帧伤害累计 `recentHeroDamage` 两席共用 | P4 | 已做（§11）：随 `CurrentRun.Hero` 换入换出 |
| `UpdateTimers` 每帧直接调用、不经 `resume` | P3 | 已做：第 10.3 节 |
| `ManaRegen` 的命名等待 `ManaRegenStartup`/`ManaRegenInterval` 是全局名字 | P4 | 未做：是调度器线程名不是字段，P4 盘点列为待定（§11.4） |
| `AddTraitToHero`/`AddTraitData` 写 `GameState.LastPickedTraitName`、`GameState.TraitsTaken`；`CurrentRun.PickedTraits`、`BannedTraits` 仍按首席记录 | P3/P4 | C 类写入与按英雄的局内记录 |
| `AddTraitData` 中 `TraitUIActivateTrait`、`MaxHealthIncreaseText`、`UpdateManaMeterUI` 等 HUD 调用（`SkipAddToHUD` 未覆盖） | P3 | D 类守卫 |
| 访客的局外成长（信物、宠物、武器形态、塔罗、死亡挑战） | 需用户决定 | 原版取自首席存档档案 |
| 访客席英雄的营地生命周期（营地仍是每次新建） | P3 | 营地属 C 类 |

### 9.9 默认开启

P2 完成后 `config.seatContext` 默认改为 `"on"`。理由：

- 离线：`tests/seat_hero.lua`、`tests/seat_context.lua`、`tests/reward_cli.lua` 在已安装原版脚本上通过；全量测试无新增失败；`off` 对照组（`tests/seat_context.lua` 第 1 段）与 cdd4cb2 相同。
- 实机：run7 的全部检查通过（§9.7）：领取、换房携带、伤害倍率与命中触发只作用于持有者、两席无敌帧对称、不变量与隔离计数为 0、存档目录未变。
- 访客席英雄表经原版初始化，完整性只剩有原因的差异；未就绪的席位仍不切换（§2），`seatctx off` 可随时退回旧路径。

仍未覆盖、开启后需注意的（§9.8）：两席同时回魔（命名等待共用）、营地中的访客席。两席无敌帧累计共用已由 P4 解决（§11）。


## 10. 无宿主席、包装注册表与守卫（D047 P3）

### 10.1 无宿主席（D048、D049、D060-5）

专用服务器不坐人，席位 1..N 对称。删除了 `hostSeat`（原来经元表默认 1）和 `serve+play` 角色（只有 `serve` 与 `play`；默认 `play`）。

唯一保留的事实是**绑定层**：引擎只有一个原版玩家单位（`_PlayerUnit`，原版 `SetupHeroObject` 把 `CurrentRun.Hero` 绑到它上），原生访客单位要在它旁边出生。`Game:StockSeat()` 给出它属于哪一席：名册里第一个入席的席位，掉线不转移（与访客席的原生通道一样随席保留）。在绑定层之上没有任何席号分支：

| 访问器 | 含义 |
| --- | --- |
| `Game:SeatHero(seat)` | 该席在本房的英雄表（原版单位那一席是原版英雄表，其他席是绑定的访客单位）；与当前任务的上下文无关 |
| `Game:Representative()`、`Game:RepresentativeSeat()` | 代表席位（D049：编号最小、在线且存活），C 类“那个英雄” |
| `Game:StockHero()`、`Game:StockSeat()` | 原版玩家单位的英雄表与席位（只在绑定层用：输入通道、访客出生点、房间跟踪） |
| `Game:SeatOfHero(unit)` | 反查席位 |
| `SeatContext.taskHero(g)` | 当前任务的英雄（`CurrentRun.Hero` 的当前值）；只有确实需要“正在运行的这个英雄”的地方用（访客进程的本地英雄、门禁） |

按席统一的路径：

| 原来的席 1 特例（`docs/trio.md` 待消除项） | 现在 |
| --- | --- |
| 输入：席 1 `HostInput`、其他席 `GuestInput`，回执两路 | 一条每席输入路由 `Game:PushInput` → `Game:InputChannel(seat)`（原版单位那一席是原版采样器，其他席是访客采样器，绑定事实决定）；回执 `Game:InputApplied(seat)`；`Use` 在所有席都是 `Game:SeatUse(seat)`（够得着的本席奖励份额或出口）。输入接入不再看 `AllowSaveLoad` |
| 奖励：席 1 原版物件和原版菜单，出口只由席 1 解锁 | 每席都领自己的份额（该席上下文里原版抽取与授予）；服务器不打开原版祝福菜单；**任一席第一次领取**做原版选择的世界部分（`RoomRequiredObjects` 清除、`LastReward`、`LootPickups`、`CheckRoomExitsReady` → `UnlockRoomExits`），物件**保留到所有在线席都领完**再按 `DestroyOnPickup` 移除；已领再领读回 `already-taken`；任何席走近按 `Use` 或原版 `UseLoot` 打开的都是自己的份额 |
| 伤害作用域只对访客席 | 对任何席：受害者或攻击者是哪一席就切到哪一席（`seat_scope` 也一样，不再排除“首席”） |
| `primary_down` 首席倒地 | `hack/down.lua` 按席记录（`game.seatDowns[seat]`）；对称倒地语义归 `down` 任务 |
| 出门：只有席 1 能在服务器 CLI 投票，服务器窗口按钮代席 1 | 任何名册席都可用 CLI；原版门的使用按使用者的席位；服务器窗口提示只显示、不投票 |
| 镜头、敌人选目标 | P5：第 12 节 |

原版单位那一席掉线（例如 `trio net 1 leave`）：它的单位留在世界里、不再接收输入；代表席位转给下一个在线存活席，静止值随之变化；进房屏障与出门投票只等在线席。**该单位在世界里应当保留、隐藏还是冻结，归 `down` 任务定义（掉线 ≠ 倒地）**。

### 10.2 原版函数包装注册表（审计 A X5）

`src/hack/hooks.lua`。每个原版全局函数只有一层：一个分发器按顺序调用该名字的全部钩子，最后调原版。钩子形如 `fn(nextFn, ...)`。每个钩子有主人（每个主人每个名字一个）和显式优先级（数字小的在外层，相同时按主人名），所以顺序与登记顺序、热更次数无关。`Damage` 的顺序：`seatContext`（决定这次按谁运行）> `worldView`（快照记录）> `seatDown`（倒地拦截，紧贴原版）。

| 主人 | 挂的原版函数 |
| --- | --- |
| `seatContext` | `resume`、`Damage`、`UpdateTimers`、C/D 守卫入口（10.3） |
| `saveGuard` | `SaveCheckpoint` |
| `roomSync` | `StartRoom`、`SetupPreActivatedEnemies` |
| `exitVote` | `AttemptUseDoor` |
| `reward` | `SpawnRoomReward`、`UseLoot` |
| `hubRoom` | `SetupHeroObject` |
| `seatScope`、`guestSplash` | `CalculateDamageMultipliers`、`CheckOnDamagedPowers`（P6 删除） |
| `worldView` | `Damage`、`CreateProjectileFromUnit`、`SetAnimation` 等快照记录 |
| `seatDown` | `Kill`、`KillHero`、`Damage`、`Heal`（`GetTargetId` 在 P5 交给 `aggro`） |
| `aggro`（P5） | `SetAI`、`GetTargetId`、`Damage`、`IsAIActive` |
| `use`（P5） | `CreateLoot` |
| `gate`（访客进程，门禁状态里另一张注册表） | 门禁的全部目标 |

- 注册表状态在 `Game` 实例上（访客在门禁状态里），热更后 `Game:Step` 发现类变了就整体重新登记（`Hooks.syncAll`：新代码没有的主人被移除），分发器不变，不叠层。
- 名字还没定义时挂起，定义后（每步 `Hooks.ensure`）接上；脚本导入时的重定义被当作新的原版（门禁每次导入时安装）。
- 别人包在我们分发器外面的包装（测试探针、其他模组）留在外层，不会被当作原版再包一层（否则会自己调用自己）；计入 `over`。
- 状态行 `hooks names=… redefined=… over=… displaced=… restored=… <名字>=<主人>>…`；卸载（`Hooks.uninstall`）把原版放回，留存的分发器直通原版。

离线：`tests/hooks.lua`（顺序、替换、拒绝、卸载、热更 25 次后单层同序、重定义、挂起、外层包装不成环），`tests/seat_guards.lua`（Game 的全部钩子单层、热更后同一分发器）。

### 10.3 C/D 守卫与 UpdateTimers

白名单按入口函数写（`src/hack/seat_context.lua`）：

| 类 | 入口 | 运行为 |
| --- | --- | --- |
| C 代表席 | `StartNewRun`、`EndRun`、`LeaveRoom`、`DoPatches` | 代表席位（出发/结束一夜、换房、存档补丁） |
| C 原版单位 | `StartRoom`、`SetupHeroObject` | 原版单位那一席（它们为引擎玩家单位做每房设置；其他席由 P2 的 `roomSetup` 在各自上下文里做） |
| C 剧情 | — | 有主语的任务按主语（D047-3 发起者为主角）；无主语时取代表席位（`resume` 的顶层规则） |
| D 刷新 | `UpdateHealthUI`、`UpdateManaMeterUI`、`UpdateLifePips` | 本窗口席位；专用服务器不坐人，用代表席位 |
| D 单条特质 | `TraitUIAdd`、`TraitUIActivateTrait`、`TraitUIRemove` | 只为本窗口席位运行（服务器窗口即代表席位），其他席跳过（它自己的窗口显示，D040/D041），计 `viewSkipped` |
| 每帧 | `UpdateTimers`（`Main.lua:481`，不经 `resume`） | 世界部分（游戏/本局时间、区域计时器）以代表席位运行一次；每英雄的计时特质（`TimedBuffKeepsake`、`ChaosTimeCurse`，`RunLogic.lua:2622-2684`）对每个持有它的其他席在该席上下文里再运行一次，期间世界时间与区域计时器保持不动（计 `timerSeat`）；它派生的线程（`RemoveTraitData`、`SacrificeHealth`、过期演出）在作用域内发起，继承该席上下文 |

计数：`repGuard`、`stockGuard`、`viewGuard`、`viewSkipped`、`timerGuard`、`timerSeat`。离线：`tests/seat_guards.lua`。

### 10.4 存档守卫（审计 A X3，D060-3）

选“拒绝”：任何席在线时，存档的写入（原版 `RequestSave` 只调用 `SaveCheckpoint`，`RunLogic.lua:2717-2723`）被拒绝，读回 `saveGuard refused=<n> allowed=<n> last=refused entry=SaveCheckpoint reason=seats-online seats=<在线席>`（`status.txt` 的 `bodies` 行末尾）；没有人在线时原版存档照常。理由：访客席的原版授予会写 `GameState.TraitsTaken`、`GameState.LastPickedTraitName`，静止值可能是访客席的英雄表，证明“存档里没有访客英雄与 H2T 字段”需要 perseat 的还原，在那之前不写。挂在 `SaveCheckpoint` 而不是 `RequestSave`，所以观察 `RequestSave` 的测试检查点仍然看得到请求。

输入接入不再依赖 `AllowSaveLoad`：`Game:PadOwner()`（原版采样器的所有者）与 `Game:SeatWorld()` 不读存档设置。发行版在 perseat 之前仍只支持关存档联机（README）：开着存档也能接入输入，但联机期间不会存档。

### 10.5 静止值、席位登记与刷新

- `Ctx.refresh(s, g, stockSeat, bound, online)` 每步运行（模式无关，访问器依赖它）；原版采样器更新前（`Game:UpdateInputOwner`）也运行一次，以便新 run/新房间的原版英雄表立即被认出。
- 原版英雄表的认定：新的 `CurrentRun`，或 `CurrentRun.Hero` 被原版换成了一张不是 H2T 静止值、也不是绑定访客英雄的表（新 run、营地、检查点恢复）。
- 模式 `on`：刷新结束时 `CurrentRun.Hero = 代表席位的英雄`。`leak` 改为“静止时是静止值以外的席位英雄”。

### 10.6 H2T 自身不再直接读写 `CurrentRun.Hero`

```
grep -rnE "CurrentRun\.Hero|run\.Hero" src --include=*.lua | grep -v "^src/hack/seat_context.lua\|^src/hack/hooks.lua" | grep -vE "^[^:]+:[0-9]+:\s*--"
```

读回为空（排除的只有整行注释；`guest_splash` 私有环境里的 `CurrentRun = { Hero = unit }` 不是游戏的 `CurrentRun`，不匹配）。原来的读取点（第 8 节旧表：`game.lua`、`stock_boon`、`guest_gate`、`stock_reward`、`world_view`、`hub_room`、`world_night`、`puppet`、`local_seat`、`guest_boon`）都改用 10.1 的访问器。

### 10.7 删除

| 删除 | 依据 |
| --- | --- |
| `Game.hostSeat`、`Game.new(session, hostSeat)` 的第二个参数、`serve+play` 角色、服务器窗口的出门按钮、`main.lua` 的营地观察引导 | D049、D060-5、D050 |
| 原版祝福菜单路径：`Stock.hostMenu`/`chooseHost`/`onGrant`/`selected`/`committed`/`generatedOptions`、`AddTraitData` 观察器 | 合并为每席份额（D049、lead 决定） |
| `stock_boon`/`guest_boon` 中 `offer.scene` 分支（`scene.lua` 已删）、未被调用的 `onGuestReroll` | D050 |
| 各模块自己的包装安装（`InstallPrimaryDown`、`InstallRoomSync`、`InstallExitVote`、`InstallSeatScope`、`seat_context` 的 `wrap`、`world_view` 的 `wrap`、门禁的 `wrappers/originals`） | X5，统一由注册表 |
| `primary_down.lua` | 改为按席的 `down.lua` |


### 10.8 实机读回（trio，`tools/seatctx/p3-live.ps1`）

`.\tools\h2t.ps1 trio run --owner p3 --expect 15m --cmd "& .\tools\seatctx\p3-live.ps1 -Out <dir>"`。每项“前态（CLI 造）→ 一个动作 → 带超时轮询的后态读回”。同一动作分别在席 1 与席 2 上从同一种前态做，结果并排比较。最终两轮 run8、run9（合入 purge1-fix 之后的代码，视频 `p3-20261202-035948-049658.mp4`、`p3-20261202-040245-130015.mp4`）全部通过：

| 测试 | 前态 | 动作 | 席 1 | 席 2 |
| --- | --- | --- | --- | --- |
| R 领奖 | `loot ApolloUpgrade` + `enter`、`met ApolloUpgrade`、`env clear`（奖励在地上） | 该席 `reward take` → `reward choose` | 自己 +1 祝福，另一席 +0；第一次领取即 `door=unlocked`；另一席的份额仍 `available` | 同左（镜像） |
| X 出门投票 | 出口已解锁、`trio door F_Combat01` | 该席 `exit <席> start`，另一席不表态（trio `exitVoteSeconds=1`） | `exitLast initiator=1 result=timeout`，两席都传送到门前（147.1），到达 F_Combat01 | `initiator=2`，其余同左 |
| H 受伤 | 有敌人的房间，`god all lock` | `hurt <席> 20` | `before=30 after=10 frame=true` | 同左 |
| M 移动 | 两席站立 | `input <席> 1 0 0.6` | 右移 ≥ 60 | 同左 |
| L 席 1 断线 | F_Combat05 清场且奖励在地上 | `trio net 1 leave`（不重连） | — | 代表席 `repSeat=2`、`online=2`，`1:Guest1:offline ... stock`；服务器 tick 继续前进；席 2 能移动、领取（+1）、独自发起出门投票 `result=go reason=all_confirmed` 并进入 F_Combat01；新房里席 2 重新绑定、代表席仍为 2、能移动；`rejoin` 后代表席回到 1 |
| S 存档守卫 | L 的前态 + `state set GameState.IllegalConversationModification=false`（trio 的安全态把它设为真，原版 `RequestSave` 会在 `SaveCheckpoint` 前返回） | 席 2 的出门投票走原版 `LeaveRoom` → `RequestSave` | — | `saveGuard refused=1 reason=seats-online seats=2`；换房照常（`LeaveRoom` 自己调 `LoadMap`，`StartNextMap` 只是存档里的起始图） |

每轮还读回：两访客 `view-status.txt` 的木偶数 > 0（32/32、26/26、结束 26/25）、`viewGuard errors` 增量 0（`docs/testing.md` 第 9 条）；不变量 `leak/foreignWrite/caught/error/detectMismatch/openAtRefresh` 全 0；`hooks names=33`，每个名字一个分发器，`Damage=seatContext>worldView>seatDown`；两访客隔离计数 0；真实存档目录 `isolation.py compare` exit 0。

过程中的失败（视频均已发布）：run1–2 脚本按 1 秒投票时限的竞争与 PowerShell 取行；run3–4 投票过门后原版 `RunLogic.lua:1079 ChooseEncounter` 报错停服——门的随机目的地在 CLI 造的一夜里没有合格遭遇（与 P3 无关，lead 另开 `doorfid`；测试先 `trio door`）；run4 在合并进行中取到锁；run5 读 `status.txt` 与游戏写入冲突；run6 探针在 `leave` 后仍报 `joined`；run7 换房后立即读回早于席 2 重新绑定。

## 11. 世界表里的英雄字段随席（D047 P4）

原版把“那个英雄”的一部分状态放在英雄表之外：`CurrentRun`、`CurrentRun.CurrentRoom`、`MapState`、`SessionMapState`、`SessionState` 的字段，以及 `CombatLogic.lua:1904` 的文件级 `local recentHeroDamage`。只切换 `CurrentRun.Hero` 时两席共用它们。P4 让这些字段随 `CurrentRun.Hero` 一起换。模块 `src/hack/seat_fields.lua`，由 `seat_context.lua` 驱动。

### 11.1 盘点方法

`python tools/research/seat_fields.py`（约 3 秒，脚本摘要 `3bfc0b4f858fc28f…`，与 §1 相同）扫描已安装的 `Content/Scripts`（不含 `Debug`/`Test` 文件），写出 `tools/research/seat_fields.tsv`：每个候选一行，列出**全部**写入点和读取点（`文件:行:函数`）。

- 世界表候选：上述五张表（含 `Encounter`/`ChallengeEncounter`）的字段，代码里至少用 4 次，且至少 70% 的使用在“自身英雄引用以 A 类为主”的函数里（A 类判定沿用 `hero_refs.py`，§1.1）。得 163 个。
- 文件级 local 候选：文件顶层的非函数 `local`，且有函数给它赋值。得 2 个：`recentHeroDamage`、`RandomLogic.lua:38 Randoms`。
- 读源码补入（扫描阈值漏掉、但在英雄受伤路径上）：`CurrentRun.HasMoneyShield`、`CurrentRun.DeathDefianceDamageBoonEligible`、`CurrentRoom.BloodDropBonus`、`CurrentRoom.UsedBlockDeath`、`SessionMapState.TimedBuffStartTimes`，以及下面“待定”里的几项。

分类规则：

- **随席**：字段记的是某一个英雄的状态，读写它的原版函数都以 `CurrentRun.Hero` 为主语（该英雄的武器、受伤、祝福、海克斯、冲刺）。按武器名作键的表也随席：两席拿同一种武器时共用一格会互相覆盖。
- **世界**：按弹体、齐射、敌人 id 作键的表（id 全局唯一，在谁的上下文里读写都对，随席反而要求每个读点都在施加者上下文里）；房间与遭遇数据；作用于整个世界的效果；C 类（档案、营地剧情）。
- **待定**：语义依赖产品决定，或随席后某个读点的上下文正确性没有被证明。

结果：随席 130 项（扫描出的世界表字段 124 + 读源码补入 5 + `recentHeroDamage`），世界 38 项（世界表 37 + `Randoms`），待定 1 项（表内）加 3 项（表外，§11.4），另有 2 处已知边界。

### 11.2 机制

- **一处换**：`seat_context.lua` 里每一个给 `CurrentRun.Hero` 赋值的地方（任务开始/继续、`Damage` 同步作用域、C/D 守卫、静止值、`seatctx off`）都经 `setHero`。模式为 `on` 时，`Fields.switch` 先把世界里当前持有者（`owner`）的 130 个值取出来存给它，再把新英雄的值放进世界。所以一个任务从开始到 `wait`、再到继续，看到的始终是它那一席的值；另一席的任务在中间运行也只看到自己的值。
- **按容器存**：每个值和它所在的容器表一起存（这一房的 `MapState`、这一局的 `CurrentRun`、`CombatLogic` 的这份原版函数）。换入时容器还是同一张表才放回存的值，否则放原版给这个容器的初值（`MapStateInit`、`SessionMapStateInit`、`RunStateInit`、建房的 `RunLogic.lua:585` 等，逐项见 §11.3）。效果就是原版的“换房重置”对每一席都成立：换房后每席从新房的初值开始，`CurrentRun` 上的字段跨房保留，新 run 全部重来。
- **收养**：`CurrentRun.Hero` 被不是 H2T 的代码换掉（新 run、营地、检查点恢复）时，世界里的值算作那张新英雄表的（计 `adopt`）。
- **文件级 local**：经包装注册表（§10.2）挂 `CheckInvulnerabilityFrameTrigger`（主人 `seatContext`）。注册表保存原版函数，`Hooks.original` 拿到它，用 `debug.getupvalue/setupvalue` 读写 `recentHeroDamage` 这个上值；钩子在函数入口确认世界里是正在运行的英雄的值（计 `entry`）。`wait` 之后的读写由 `resume` 处的换入换出覆盖。不改原版文件。
- **关闭**：模式 `off`（或从未打开）时不换，行为与原版相同；`seatctx off` 先把世界换回原版单位那一席的值。

成本：一次换出加换入约 45 µs（luatex 5.3，130 项）。按 §6 的实机切换频率（每秒约 30 次切换、每次两次换）估算，每秒约 3 ms、每帧约 0.02 ms。

### 11.3 随席字段（130 项）

“使用”是 `seat_fields.tsv` 里的总次数和写/读次数，全部读写点见该文件；补入项标“读源码补入”。

| 字段 | 原版出处（初值或首个写入） | 使用（写/读） | 理由 |
| --- | --- | --- | --- |
| `recentHeroDamage（文件级 local）` | `CombatLogic.lua:1904`，初值 `0` | 6（写 4，读 2） | 受击英雄的无敌帧伤害累计（`CheckInvulnerabilityFrameTrigger` 跨 `wait` 读写）；两席共用时一席的伤害会让另一席提前进无敌帧 |
| `CurrentRun.SurfacePenaltyCumulativeDamage` | `MetaUpgrades.lua:50`，初值 `nil` | 5（写 2，读 3） | D061-4：地表诅咒对该英雄的累计伤害（`SurfaceHealthPenalty` 以 `CurrentRun.Hero` 为主语循环） |
| `CurrentRun.TotalDamageTaken` | `RunLogic.lua:344`，初值 `0` | 10（写 3，读 7） | 该英雄本局的累计或资格（只在该英雄的受伤、祝福、海克斯路径里读写） |
| `CurrentRun.SpellCharge` | `RunLogic.lua:431`，初值 `0` | 34（写 10，读 24） | 该英雄本局的累计或资格（只在该英雄的受伤、祝福、海克斯路径里读写） |
| `CurrentRun.LifestealUses` | `CombatLogic.lua:1100`，初值 `nil` | 7（写 3，读 4） | 该英雄本局的累计或资格（只在该英雄的受伤、祝福、海克斯路径里读写） |
| `CurrentRun.HasMoneyShield` | `CombatLogic.lua:1352`，初值 `nil` | —（读源码补入） | 该英雄本局的累计或资格（只在该英雄的受伤、祝福、海克斯路径里读写） |
| `CurrentRun.DeathDefianceDamageBoonEligible` | `CombatLogic.lua:2212`，初值 `nil` | —（读源码补入） | 该英雄本局的累计或资格（只在该英雄的受伤、祝福、海克斯路径里读写） |
| `CurrentRun.CurrentRoom.BloodDropCount` | `RunLogic.lua:585`，初值 `0` | 12（写 3，读 9） | 该英雄本房的计数或标志（`RunLogic.lua:585` 建房时给初值） |
| `CurrentRun.CurrentRoom.BloodDropBonus` | `RunLogic.lua:586`，初值 `0` | —（读源码补入） | 该英雄本房的计数或标志（`RunLogic.lua:585` 建房时给初值） |
| `CurrentRun.CurrentRoom.UsedBlockDeath` | `CombatLogic.lua:2306`，初值 `nil` | —（读源码补入） | 该英雄本房的计数或标志（`RunLogic.lua:585` 建房时给初值） |
| `MapState.WeaponCharge` | `RoomLogic.lua:343`，初值 `{}` | 42（写 7，读 35） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.HealthBufferSources` | `RoomLogic.lua:326`，初值 `{}` | 20（写 8，读 12） | 该英雄的护甲来源（`AddHealthBuffer` 作用于 `CurrentRun.Hero`） |
| `MapState.HeroNotStopsProjectile` | `RoomLogic.lua:312`，初值 `{}` | 4（写 3，读 1） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.SprintShields` | `RoomLogic.lua:333`，初值 `0` | 8（写 3，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.BossShieldTriggers` | `RoomLogic.lua:334`，初值 `0` | 7（写 3，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.TorchFireIndex` | `RoomLogic.lua:337`，初值 `1` | 6（写 4，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.HexCooldownDodgeChance` | `RoomLogic.lua:339`，初值 `0` | 4（写 2，读 2） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HostilePolymorph` | `EffectLogic.lua:279`，初值 `nil` | 40（写 6，读 34） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.TransformArgs` | `SpellLogic.lua:1440`，初值 `nil` | 32（写 10，读 22） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.WeaponDataValues` | `WeaponLogic.lua:1363`，初值 `nil` | 18（写 6，读 12） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.ProjectileDataValues` | `WeaponLogic.lua:1391`，初值 `nil` | 15（写 6，读 9） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.ExRelativeProjectileProperties` | `WeaponLogic.lua:1377`，初值 `nil` | 11（写 5，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.BlinkDropTrail` | `EventPresentation.lua:2704`，初值 `nil` | 15（写 5，读 10） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.AttachedBallProjectileId` | `PowersLogic.lua:6200`，初值 `nil` | 12（写 2，读 10） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.LeapCritCharges` | `SpellLogic.lua:2266`，初值 `nil` | 12（写 3，读 9） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.MarkedDaggerTargetId` | `WeaponLogic.lua:489`，初值 `nil` | 12（写 1，读 11） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.AttachedStormProjectileIds` | `PowersLogic.lua:3023`，初值 `nil` | 11（写 5，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.AttachedStormProjectileId` | `WeaponLogic.lua:239`，初值 `nil` | 7（写 1，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.AttachedStormTargetId` | `PowersLogic.lua:6203`，初值 `nil` | 8（写 2，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.CastStorms` | `PowersLogic.lua:2958`，初值 `nil` | 10（写 3，读 7） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.SprintStorms` | `PowersLogic.lua:3008`，初值 `nil` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.LavaProjectiles` | `PowersLogic.lua:1919`，初值 `nil` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.DaggerBlockShieldActive` | `PowersLogic.lua:4107`，初值 `nil` | 9（写 4，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.DaggerCharges` | `CombatLogic.lua:3598`，初值 `nil` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.DaggerCharging` | `WeaponLogic.lua:477`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.MarkDaggerEnemyId` | `WeaponLogic.lua:485`，初值 `nil` | 9（写 4，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.MarkedTargetId` | `WeaponLogic.lua:2274`，初值 `nil` | 9（写 1，读 8） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.MarkEnemyId` | `WeaponLogic.lua:2269`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.ThrowWeaponInterval` | `PowersLogic.lua:5297`，初值 `nil` | 9（写 5，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.PlayerAlphaFlags` | `EventPresentation.lua:3140`，初值 `nil` | 8（写 4，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.SprintShieldFx` | `PowersLogic.lua:3141`，初值 `nil` | 7（写 1，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.SprintShieldTrait` | `PowersLogic.lua:3140`，初值 `nil` | 4（写 1，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.BossShieldFx` | `RoomLogic.lua:2835`，初值 `nil` | 6（写 1，读 5） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `MapState.CrowdCharmedEnemy` | `PowersLogic.lua:3371`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.UsedBlockDeath` | `CombatLogic.lua:2305`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.ClearCastWeapons` | `EffectLogic.lua:651`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.ClearCastPrimed` | `PowersLogic.lua:1824`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.FrenzyHits` | `PowersLogic.lua:6686`，初值 `nil` | 5（写 1，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.LobCharge` | `WeaponLogic.lua:1643`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.SpellFireOnRelease` | `SpellLogic.lua:1685`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `MapState.FrenzyPropertyChanges` | `EffectLogic.lua:1394`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HexMoveSpeedPropertyChanges` | `SpellLogic.lua:363`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HexSpeedPropertyChanges` | `SpellLogic.lua:2131`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.KeepsakeSpeedPropertyChanges` | `PowersLogic.lua:5890`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.TimeSlowSpeedPropertyChanges` | `SpellLogic.lua:1369`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.MiasmaPropertyChanges` | `EffectLogic.lua:775`，初值 `nil` | 4（写 1，读 3） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.OverheatSpeedPropertyChanges` | `EffectLogic.lua:1307`，初值 `nil` | 4（写 1，读 3） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.OriginMarkers` | `RoomLogic.lua:362`，初值 `{}` | 33（写 10，读 23） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.TorchOrbitIds` | `RoomLogic.lua:375`，初值 `{}` | 15（写 6，读 9） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.LobLock` | `RoomLogic.lua:377`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层（加/去时按“空则解锁”判断） |
| `SessionMapState.SpecialLock` | `RoomLogic.lua:378`，初值 `{}` | 7（写 4，读 3） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.BlinkLock` | `RoomLogic.lua:379`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层（加/去时按“空则解锁”判断） |
| `SessionMapState.CastLock` | `RoomLogic.lua:380`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层（加/去时按“空则解锁”判断） |
| `SessionMapState.SuitLock` | `RoomLogic.lua:381`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层（加/去时按“空则解锁”判断） |
| `SessionMapState.ChargeStageManaSpend` | `RoomLogic.lua:382`，初值 `{}` | 8（写 5，读 3） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.TimedBuff` | `RoomLogic.lua:387`，初值 `0` | 7（写 3，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.TimedBuffStartTimes` | `RoomLogic.lua:388`，初值 `{}` | —（读源码补入） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SpellMultiuseCount` | `RoomLogic.lua:391`，初值 `0` | 8（写 4，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.BlockWeaponFailedToFire` | `RoomLogic.lua:411`，初值 `{}` | 10（写 9，读 1） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.DifferentOmegaVolleys` | `RoomLogic.lua:419`，初值 `{}` | 24（写 9，读 15） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.DifferentOmegaProjectileIds` | `RoomLogic.lua:420`，初值 `{}` | 28（写 16，读 12） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.PendingStageManaRefund` | `RoomLogic.lua:424`，初值 `{}` | 5（写 3，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.MaxChargeStageReached` | `RoomLogic.lua:426`，初值 `{}` | 5（写 3，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.HitSimSlowOverride` | `RoomLogic.lua:428`，初值 `{}` | 7（写 3，读 4） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.SprintBonusVolleys` | `RoomLogic.lua:434`，初值 `{}` | 16（写 10，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.BlockStagedCharge` | `RoomLogic.lua:438`，初值 `{}` | 10（写 8，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.AutoMagnetizeIds` | `RoomLogic.lua:441`，初值 `{}` | 7（写 3，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.DarkSide` | `RoomLogic.lua:445`，初值 `{}` | 5（写 3，读 2） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.MapSpeedMultiplier` | `RoomLogic.lua:451`，初值 `1` | 23（写 11，读 12） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.TempArmorPresentation` | `RoomLogic.lua:457`，初值 `{}` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.TempArmorPresentationOut` | `RoomLogic.lua:458`，初值 `{}` | 5（写 4，读 1） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.SprintActive` | `WeaponLogic.lua:101`，初值 `nil` | 22（写 5，读 17） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SprintStartTime` | `WeaponLogic.lua:104`，初值 `nil` | 7（写 1，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SprintStartEventsFired` | `WeaponLogic.lua:103`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SprintSoundId` | `PowersLogic.lua:1884`，初值 `nil` | 8（写 3，读 5） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.SprintWeaponSoundId` | `WeaponLogic.lua:107`，初值 `nil` | 8（写 3，读 5） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.SprintBonusCharge` | `MetaUpgradeLogic.lua:691`，初值 `nil` | 8（写 4，读 4） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.WaitUntilAutoSprintInput` | `WeaponLogic.lua:207`，初值 `nil` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.EndAutoSprintThread` | `WeaponLogic.lua:163`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.TargetedEnemies` | `WeaponLogic.lua:2563`，初值 `nil` | 26（写 6，读 20） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.BlockSpellCharge` | `SpellLogic.lua:770`，初值 `nil` | 19（写 17，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.DrinkCritCharges` | `PowersLogic.lua:2103`，初值 `nil` | 14（写 4，读 10） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.DaggerCritTicks` | `PowersLogic.lua:4162`，初值 `nil` | 12（写 2，读 10） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.SpellWorldReadyFx` | `SpellLogic.lua:586`，初值 `nil` | 12（写 6，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.LaserSpellDown` | `SpellLogic.lua:1868`，初值 `nil` | 11（写 3，读 8） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.LaserHitTargets` | `SpellLogic.lua:1831`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SuitCost` | `WeaponLogic.lua:2567`，初值 `nil` | 10（写 4，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SuitBlockGraphic` | `WeaponLogic.lua:2496`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.CancelSuitExBlinkForce` | `WeaponLogic.lua:297`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.ExistingMissileTargetId` | `WeaponLogic.lua:2404`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SupaySoundId` | `PowersLogic.lua:6616`，初值 `nil` | 10（写 4，读 6） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.EmpoweredEx` | `WeaponLogic.lua:1860`，初值 `nil` | 8（写 2，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.TorchExSpecial` | `WeaponLogic.lua:1909`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.TorchPrimaryCacheDirty` | `TraitLogic.lua:604`，初值 `nil` | 6（写 5，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.TorchSpecialCacheDirty` | `TraitLogic.lua:603`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.CauseOfDeathOverride` | `KeepsakeLogic.lua:465`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.BlockDeathCauseOfDeath` | `CombatLogic.lua:2321`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.BlockDeathCauseOfDeathDisplay` | `CombatLogic.lua:2322`，初值 `nil` | 5（写 4，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.LastHeroDamage` | `SpellLogic.lua:2411`，初值 `nil` | 7（写 1，读 6） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.LastSpeedChange` | `PowersLogic.lua:1098`，初值 `nil` | 7（写 2，读 5） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.MagnetismMultiplier` | `WeaponLogic.lua:1648`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SpellInProgress` | `SpellLogic.lua:1786`，初值 `nil` | 7（写 4，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.SpellUsed` | `SpellLogic.lua:389`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.InsideCastSpeedPropertyChanges` | `PowersLogic.lua:514`，初值 `nil` | 6（写 1，读 5） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.LastCastProjectileId` | `MetaUpgradeLogic.lua:313`，初值 `nil` | 6（写 1，读 5） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.LastCastProjectileVolley` | `MetaUpgradeLogic.lua:314`，初值 `nil` | 4（写 1，读 3） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.LastHestiaProjectileId` | `PowersLogic.lua:1660`，初值 `nil` | 4（写 1，读 3） | 挂在该英雄单位上的弹体、障碍物、音效或特效句柄，以及它的上限队列 |
| `SessionMapState.DeactivatePerfectDamageBonus` | `PowersLogic.lua:5228`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.LowHealthPresentation` | `EventPresentation.lua:452`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.ValidEffects` | `SpellLogic.lua:667`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.ActiveSkullImpulse` | `PowersLogic.lua:5287`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.ThrowWeaponDeferred` | `WeaponLogic.lua:1614`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.CumulativeManaRegen` | `PowersLogic.lua:6695`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.NextPerfectChargeTimeStart` | `WeaponLogic.lua:1813`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.NextPerfectChargeTimeEnd` | `WeaponLogic.lua:1814`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.OlympianBoonCountBoost` | `PowersLogic.lua:3133`，初值 `nil` | 4（写 1，读 3） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.PoseidonRegeneration` | `SpellLogic.lua:473`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.PoseidonSprintSpent` | `PowersLogic.lua:1897`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionMapState.ShivaMaxStackPresentation` | `EffectLogic.lua:1232`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志（只在处理该英雄事件的原版函数里读写） |
| `SessionState.PropertyChangeList` | `RoomLogic.lua:119`，初值 `{ WeaponChanges = {}, ProjectileChanges = {}, EffectChanges = {} }` | 33（写 3，读 30） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |

### 11.4 世界与待定

| 字段 | 原版出处（首个写入） | 使用（写/读） | 分类 | 理由 |
| --- | --- | --- | --- | --- |
| `CurrentRun.CurrentRoom.Encounter.BossKillPresentation` | `CombatPresentation.lua:2637` | 41（写 20，读 21） | 世界 | 守卫击杀演出的遭遇状态 |
| `CurrentRun.CurrentRoom.ChallengeEncounter.InProgress` | `CombatLogic.lua:1787（只读）` | 8（写 0，读 8） | 世界 | 遭遇数据，只读 |
| `CurrentRun.CurrentRoom.Encounter.BossKillGlobalVoiceLines` | `CombatPresentation.lua:2801（只读）` | 8（写 0，读 8） | 世界 | 遭遇数据，只读 |
| `CurrentRun.CurrentRoom.Encounter.DeathExtraSounds` | `CombatPresentation.lua:2805（只读）` | 8（写 0，读 8） | 世界 | 遭遇数据，只读 |
| `CurrentRun.CurrentRoom.Encounter.DelayedStart` | `PowersLogic.lua:1935（只读）` | 8（写 0，读 8） | 世界 | 遭遇数据，只读 |
| `CurrentRun.CurrentRoom.Encounter.Completed` | `EventPresentation.lua:454（只读）` | 7（写 0，读 7） | 世界 | 遭遇是否完成 |
| `CurrentRun.CurrentRoom.Encounter.StartTime` | `GiftLogic.lua:105（只读）` | 7（写 0，读 7） | 世界 | 遭遇开始时刻 |
| `CurrentRun.CurrentRoom.CauseOfDeathDisplayData` | `PatchLogic.lua:766` | 7（写 1，读 6） | 世界 | 房间数据，只读 |
| `CurrentRun.CurrentRoom.BackupCauseOfDeath` | `CombatLogic.lua:2320（只读）` | 6（写 0，读 6） | 世界 | 房间数据，只读 |
| `CurrentRun.CurrentRoom.MaintainSpellCharge` | `PatchLogic.lua:763` | 4（写 1，读 3） | 世界 | 房间数据，只读 |
| `CurrentRun.CurrentRoom.RestoreUnlockRoomExits` | `RoomLogic.lua:5820（只读）` | 4（写 0，读 4） | 世界 | 房间数据，只读 |
| `CurrentRun.CurrentRoom.SummonEnemyName` | `CombatLogic.lua:2886` | 8（写 2，读 6） | 世界 | 世界里最后被杀的敌人名（`KillEnemy`）；原版任何击杀都算，召唤海克斯读它 |
| `CurrentRun.CurrentRoom.SpeedModifier` | `CombatLogic.lua:141` | 5（写 3，读 2） | 世界 | 只有 `RecordSpeedModifier` 自己读，不影响规则 |
| `CurrentRun.CurrentRoom.Encounter.TookChaosCurseDamage` | `PowersLogic.lua:62` | 4（写 3，读 1） | 世界 | 只被死亡演出读（C/D） |
| `CurrentRun.SaveFirstKeepsakeSwapped` | `DeathLoopLogic.lua:54` | 4（写 3，读 1） | 世界 | 档案信物（C 类，`KillHero`、信物界面）；访客的局外成长归 perseat（D058） |
| `MapState.SpellSummons` | `CombatLogic.lua:4065` | 31（写 8，读 23） | 世界 | 召唤物单位引用，全局唯一；`Kill` 在任意上下文里移除 |
| `MapState.EncounterOverride` | `EncounterLogic.lua:2924` | 10（写 2，读 8） | 世界 | 田野遭遇的笼子遭遇（房间） |
| `MapState.BlockSpawns` | `CombatPresentation.lua:2674` | 5（写 4，读 1） | 世界 | 守卫击杀、英雄死亡后停止刷怪（世界） |
| `MapState.TypeIdsCache` | `CombatPresentation.lua:3480` | 4（写 2，读 2） | 世界 | 按类型名缓存的物件 id |
| `SessionMapState.ClearBonusOnHitProjectileIds` | `CombatLogic.lua:361` | 13（写 7，读 6） | 世界 | 按弹体 id 记，id 全局唯一，任何上下文读写都对 |
| `SessionMapState.InvalidSplitIds` | `PowersLogic.lua:5622` | 8（写 6，读 2） | 世界 | 按弹体 id 记 |
| `SessionMapState.ValidSplitIds` | `PowersLogic.lua:5617` | 8（写 6，读 2） | 世界 | 按弹体 id 记 |
| `SessionMapState.ExistingMissileTargetIds` | `PowersLogic.lua:5719` | 6（写 4，读 2） | 世界 | 按弹体 id 记 |
| `SessionMapState.ProjectileChargeStageReached` | `CombatLogic.lua:3180` | 6（写 3，读 3） | 世界 | 按弹体齐射（volley）id 记 |
| `SessionMapState.MarkedEnemies` | `PowersLogic.lua:5542` | 5（写 3，读 2） | 世界 | 按弹体 id 记 |
| `SessionMapState.PolymorphIgnores` | `EventLogic.lua:1525` | 5（写 3，读 2） | 世界 | 按敌人 id 记 |
| `SessionMapState.AnubisShadeIds` | `PowersLogic.lua:1409` | 4（写 3，读 1） | 世界 | 按召唤物 id 记，遭遇结束统一清理 |
| `SessionMapState.ChronosPolymorphChallengeEndPresentation` | `EncounterPresentation.lua:744` | 4（写 2，读 2） | 世界 | 遭遇演出 |
| `SessionMapState.DoubleStrikeProjectiles` | `CombatLogic.lua:3467` | 4（写 3，读 1） | 世界 | 按弹体 id 记 |
| `SessionMapState.MidEncounterSpawns` | `CombatLogic.lua:4042` | 4（写 2，读 2） | 世界 | 刷出的敌人 id |
| `SessionMapState.PulseAmmoVolleys` | `RoomLogic.lua:372` | 4（写 2，读 2） | 世界 | 按齐射 id 记 |
| `SessionMapState.SpawnKillRecord` | `PowersLogic.lua:4702` | 4（写 3，读 1） | 世界 | 按敌人 id 记 |
| `SessionMapState.SuitBonusProjectileId` | `RoomLogic.lua:467` | 4（写 2，读 2） | 世界 | 按弹体 id 记 |
| `SessionMapState.TimeSlowActive` | `SpellLogic.lua:1246` | 4（写 2，读 2） | 世界 | 海克斯时停作用于整个世界（`StartSpellSlow`），敌人伤害加成读它 |
| `SessionMapState.ValidSuperchargeCastIds` | `CombatLogic.lua:3769` | 4（写 3，读 1） | 世界 | 按弹体 id 记 |
| `SessionState.EarlyDetonationProjectileIds` | `CombatLogic.lua:3726` | 5（写 3，读 2） | 世界 | 按弹体 id 记 |
| `SessionState.FreeSeekProjectileIds` | `RoomLogic.lua:117` | 5（写 3，读 2） | 世界 | 按弹体 id 记 |
| `SessionState.BlinkChargeDuration` | `HubPresentation.lua:3254` | 4（写 2，读 2） | 世界 | 营地固定冲刺演出（C 类剧情） |
| `SessionMapState.ReverseBurn` | `SpellLogic.lua:2471` | 4（写 2，读 2） | 待定 | 海克斯状态，但读点 `HandleBurnTicks` 在敌人灼烧效果的任务里：随席要求该任务带施加者的上下文，须实机核实 |
| `Randoms`（RandomLogic.lua:38 文件级 local） | `RandomLogic.lua:54 RandomInit` | 6（写 1） | 世界 | 世界随机序列；每席的独立随机已有私有随机流（D001/D025，§9.3） |

表外的待定项与已知边界：

| 项 | 原版位置 | 分类 | 理由 |
| --- | --- | --- | --- |
| `Encounter.PlayerTookDamage`、`ChallengeEncounter.PlayerTookDamage` | `CombatLogic.lua:1778/1788` 写，`RewardLogic.lua:463`、`EncounterLogic.lua:1500`、`EventLogic.lua:511/531` 读 | 待定 | “本遭遇无伤”奖励与挑战是按队还是按席：产品决定。现在任一席受伤都记在共享的遭遇上 |
| `CurrentRun.CurrentRoom.TempHealth` | `CombatLogic.lua:1397` 减，`RoomLogic.lua:4163` 结算 | 待定 | 写入来自数据，脚本里找不到授予点；没有证据确定它属于哪一席 |
| 命名线程 `ManaRegenStartup`、`ManaRegenInterval`、`SpeedModifierFalloff` | `ManaLogic.lua:307-357`、`CombatLogic.lua:147` | 待定 | 不是字段，是调度器的线程名（`SetThreadWait`、`HasThread`、`killTaggedThreads`）。两席同时回魔时后启动的一席会因同名线程已在而返回（§9.8）。要每席一套名字，需要在这几个调度函数上按席加前缀，属于另一种机制 |
| 跨房携带 | `CarryOverBloodDropBonus` 读 `prevRoom.BloodDropCount`（`PowersLogic.lua:910`），`LeaveRoom` 把 `SessionMapState.TimedBuffStartTimes` 抄到下一房（`RoomLogic.lua:4308`） | 边界 | 字段本身随席；但读上一房、写下一房的这一步在代表席位的上下文里运行一次（`LeaveRoom` 是 C 守卫），其他席的这两项不跨房 |
| 遭遇开始的每英雄部分 | `StartEncounterEffects`（`RoomLogic.lua:2799/2834`：重置 `SpellUsed`、设置 `BossShieldTriggers`） | 边界 | 字段随席；该函数只以代表席位运行一次，其他席不在遭遇开始时重置/设置。归每英雄的遭遇钩子（后续阶段） |

### 11.5 读回

- `h2t.ps1 seatctx fields [seat] [key ...]`、`trio seatctx fields ...`：每席一行，列出点名的字段，不点名时列出不在原版初值的字段；末行是状态行。
- 状态行（`seatctx status`、`status.txt`）：`seatFields fields=130 owner=<世界当前属于哪一席> swaps=<换的次数> adopt=<收养> reset=<换入时按新容器给初值的次数> entry=<文件级 local 的函数入口> locals=ok|missing:<名字>`。`locals=missing` 表示原版函数里找不到该上值（脚本改版），此时该项不换。
- `trio hurt <席> <n> [<席> <n> ...]`：同一服务器步内依次原版 `Damage`，每次回读 `before/after/frame`，最后回读各席 `recent=`（`recentHeroDamage`）。

### 11.6 离线验收

`tests/seat_fields.lua`（`tests/all.py` 的 `lua/seat_fields`，已安装原版脚本 + 真实的 `hack/game.lua` 安装）：

| 检查 | 内容 |
| --- | --- |
| 清单 | 每项唯一；每项的原版出处行确实写到这个字段，`{}`/数字初值与原版该行一致；`CheckInvulnerabilityFrameTrigger` 只有一层钩子 |
| 每项互不干扰 | 130 项逐项：席 1 写 A，席 2 的上下文里看到原版初值并写 B，回到席 1 读到 A、席 2 读到 B，嵌套作用域同样 |
| 跨 `wait` | 席 2 的任务写值后 `wait`，席 1 的任务在中间写自己的值，两个任务继续后各读到自己的 |
| 原版无敌帧 | 两席各受 10（阈值 15）同一帧：都无无敌帧，`seatctx fields` 读回 10/10；席 1 再受 10：席 1 进无敌帧、累计清零，席 2 仍 10；0.6 s 后席 2 在自己的任务里回到 0 |
| 对照组 | 关掉换值（只换 `CurrentRun.Hero`）：同样两次 10，席 2 因共享累计 20 进无敌帧 |
| 换房 | 原版 `MapStateInit`/`SessionMapStateInit` + 新房：两席都从新容器的原版初值开始；`CurrentRun` 上的字段（诅咒累计）各自保留 |
| 收养 | 原版换了 `CurrentRun.Hero`：新英雄保有世界里的值，另一席看不到 |
| 关闭 | `seatctx off` 后世界回到原版单位那一席的值、不再换；再 `on` 时另一席的值还在 |
| 原版地表诅咒 | 两席各在自己上下文里启动原版 `SurfaceHealthPenalty`：每跳各自累计 1、2，伤害 2、3（共享时为 2/3 与 4/5） |
| 热更 | 重装钩子 5 次仍一层，存的值不丢 |
| 不变量 | `leak/foreignWrite/openAtRefresh/caught/error` 全 0 |

### 11.7 实机读回（trio，`tools/seatctx/p4-live.ps1`）


`.\tools\h2t.ps1 trio run --owner p4 --expect 10m --cmd "& .\tools\seatctx\p4-live.ps1 -Out <dir>"`。每项“前态（CLI 造）→ 一个动作 → 带超时轮询的后态读回”，席 1、席 2 都是在线席，服务器不坐人。原版无敌帧阈值：最大生命 30 时 max(30×0.25, 15) = 15（`HeroData.lua:42-43`），累计窗口 0.6 s。

| 测试 | 前态 | 动作 | 后态读回（run4、run5 相同） |
| --- | --- | --- | --- |
| F1 同一步两席受伤 | `enter F_Combat02`（god lock）、`env clear`、`god all off`、`hp <席> max`；两席 `recentHeroDamage=0`、30/30 | `trio hurt 1 10 2 10`（两次原版 `Damage` 在同一服务器步） | 两次 `frame=false`、各 30→20，`recent=1:10,2:10`（共享时席 2 会以 20 ≥ 15 进无敌帧）；0.6 s 内两席各自回到 0；两访客 HUD 本席 20/20 |
| F2 席 1 越过自己的阈值 | F1 后态，`hp <席> max` | `trio hurt 1 10 2 10 1 10` | 无敌帧 `false/false/true`，`recent=1:0,2:10`（席 1 的无敌帧清零自己的累计，席 2 的不动）；访客 HUD 10 / 20 |
| S 地表诅咒（D061-4） | god lock；`trio trait 1 add SurfacePenalty`、`trio trait 2 add SurfacePenalty`（原版 `AddTraitToHero` 在该席上下文里运行特质设置，诅咒随即在该席启动并跳一次）：`SurfacePenaltyCumulativeDamage` 1:1 2:1；`hp` 满 | `god all off` | 两跳之后两席累计都是 3，HP 都是 30-(1+2)-(1+3)=23；访客 HUD 23/23。共享时同一轮两席会把一个值各加一次，读到 1 与 2 并失去不同的生命 |

每轮还读回：两访客木偶 32、`viewGuard errors` 增量 0（`docs/testing.md` 第 9 条）；不变量 `leak/foreignWrite/staleContext/openAtRefresh/detectMismatch/caught/error` 全 0；`seatFields fields=130 ... locals=ok`；钩子 `CheckInvulnerabilityFrameTrigger=seatContext`（一层）；真实存档目录 `isolation.py compare` exit 0。

“地表”前态：诅咒是特质驱动的（`TraitData.lua:1215`，`SetupFunction = StartSurfaceHealthPenalty`），CLI 授予特质即造出与地表相同的诅咒状态，不需要进地表地图；地表地图本身的其他规则不在本项内。

各轮（视频均已发布）：

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| run1 `p4-20261202-051609` | F1、F2 通过；S 失败 | 诅咒在加特质时就启动（不是进房时），脚本期望错；改为动作 `god all off`，按实际跳数算期望 |
| run2 | 未开始（无视频） | trio 热更新超时（两访客未报告重载），锁释放 |
| run3 `p4-20261202-053702` | 数据全部符合（S：3/3、HP 23/23） | 期望值一行 PowerShell 逗号优先级错误，脚本中止 |
| run4 `p4-20261202-054257` | 游戏读回全部通过 | 末尾读 `status.txt` 的钩子行恰逢写入、读到空行；改为重试 |
| run5 `p4-20261202-054603` | **全部通过**（exit 0） | — |

## 12. 选择型规则、每席 use、过场主角、镜头（D047 P5）

### 12.1 敌人选目标（`src/gameplay/aggro.lua`、`src/hack/aggro.lua`）

用户规则（问题图）：高概率攻击最近一次攻击它的席，低概率选其他人。实现：

- **决策点** = 原版 `GetTargetId`（EnemyAILogic.lua:5372，各 AI 函数每轮调用一次）。候选 = 在线、英雄在本房、存活（未死、HP>0）、未被按住倒地、可被瞄准（`UntargetableFlags` 为空；都不可瞄准时取全部存活席）的席。
- **选择**：只有一个候选 → 它；最近一次伤害它的席（`Damage` 钩子记录 `AttackerTable`/`AttackerId` 对应的席）是候选 → 概率 `config.aggroLastAttacker`（默认 0.8）选它，否则在其他候选中均匀选；没人打过它 → 最近的候选（原版 `GetClosest`）。随机数用私有 Park–Miller 流（D001/D025：不动世界随机序列），`aggro seed <n>` 可固定。
- **AI 任务跟随目标**：`SetAI` 钩子标记“这个协程是该敌人的 AI 任务”（原版所有 AI 都以 `thread(SetAI, name, enemy)` 开始）。在该任务里做出的决策用 `Ctx.retask` 把任务的席位上下文设为所选席，跨 `wait` 保持到下一次决策，所以 AI 函数里 98 处 `CurrentRun.Hero` 读取（距离、角度、视线、`TargetPlayer`）都指向目标；不在 AI 任务里的调用（受伤敌人的 `OnDamagedFireProjectiles`，PowersLogic.lua:89）只在一次同步作用域里按所选席调用。`seatctx off` 时把原版返回的原版英雄 id 换成所选席的单位 id。
- **全员倒地才停**：原版 `StagedAI`（每阶段开头 `CurrentRun.Hero.IsDead` 即停，5605）与 `IsAIActive`（5783）只看“那个英雄”。retask 过的 AI 任务在继续时若目标已不存活，交给存活的代表席（`aiFollowLive` 计数）；`IsAIActive` 在上下文是已死席而仍有存活席时以代表席询问（`activeLive`）。所以只要还有一席站着，守卫与普通敌人都不停；全员倒地（原版单位那一席最终走原版 `Kill`）才停。
- `Down.target`（P3 的“倒地席改打最近存活席”）删除：倒地席本来就不是候选。
- 读回（`status.txt`、`trio aggro status|clear|seed`）：`aggro p=0.80 decisions=… attacker=… other=… closest=… only=… scoped=… mapped=… activeLive=…`；每个敌人一行 `aggroEnemy id=… last=<最近攻击者席> hits=… decisions=… picks=<规则选择按席> targeted=<原版答案是该席单位的次数按席>`。

### 12.2 每席 use（`src/hack/seat_use.lua`，M0 G6，D037）

`Game:SeatUse(seat, target)` 是唯一入口：CLI `use <席> [对象id|原版名]`（`trio use`）、该席窗口的 Use 键（输入帧 Use 位 → `PushInput` → `SeatUse(seat)`）、`reward take` 都走它。`target` 为空 = 按键：该席英雄 `InteractDistance`（缺省 200）内最近的可用对象；显式目标不看距离。候选：`MapState.ActiveObstacles`、`LootObjects`、`ActiveEnemies` 里有原版用法（`OnUsedFunctionName` 或 `OnUseEvents`）且引擎 `IsUseable` 的对象，加上可用的出口门。`use list <席>` 列出候选、种类与距离。

| 种类 | 对象 | 做什么 |
| --- | --- | --- |
| share | 本房的 loot 奖励：祝福、锤子（WeaponUpgrade）、石榴（StackUpgrade） | 打开该席自己的份额（`reward take`），`reward choose` 授予（D078：服务器不开原版选择界面） |
| door | 出口门 | 发起/加入 D039 投票 |
| vote | 跨图或开夜的使用（D061-1）：船舵 `ShipsSteeringWheel*`（`OnUseEvents UseShipWheel*`）、`UseEscapeDoor`、`DeathAreaSwitchRoom`、`UseDreamRunDoor` | 发起/加入同一个 D039 投票；通过或到点时由发起者在其上下文里跑原版使用（`Game:VoteTargetCheck`，`CarryExitVote`） |
| pickup | 房间必需的免费消耗品（D062，`UseConsumableItem`） | 每席一份，见 12.3 |
| loot | 其余 loot（商店、额外奖励） | 拒绝：它的原版使用会在服务器上开选择界面（D078） |
| object | 其余一切：床、镜、笼、`EndRunBoon`、釜、NPC（`UseNPC`）、商店物品 | 一次，在使用者上下文里跑原版 |

原版 `OnUsed` 处理体（InteractLogic.lua:303-353：RecordUse、OnUseEvents、OnUsedGameStateRequirements、DisableOnUse、UseSound、语音、`CallFunctionName(OnUsedFunctionName, usee, args, user)`、NotifyName）只有一份实现 `Game:RunStockUse(seat, object, kind)`：在该席作用域里 `thread` 起原版任务，任务保持该席上下文（D047-3：使用者是它引出的一切的主语，演出也是）。任务被记录（`useTask … running ok error`）。dialog 的 NPC 分支合并时收敛到它（lead 决定）。

### 12.3 非祝福奖励每席一份（D062）

每份由原版在该席上下文授予；物件留到所有在线席都领完：

- **loot（祝福、锤子、石榴，lead 决定、D078）**：与祝福同一份额：在该席上下文里用原版 `SetTraitsOnLoot`（私有随机流）抽该席自己的选项，`reward choose` 用原版授予——祝福与锤子 `AddTraitToHero`，石榴（`StackOnly`）`IncreaseTraitLevel` 升该席自己持有的特质（UpgradeChoiceLogic.lua:958-962）。服务器不开 `OpenUpgradeChoiceMenu`；选择界面由各席窗口呈现（guestui）。原来服务器侧的“未跟踪原版菜单 + 按按钮”路径与 `RespawnAfterUse` 留副本的做法删除。
- **消耗品（`UseConsumableItem`）**：非最后一席在一个原地生成的不可见替身（`BlankObstacle`）上跑原版使用：原版的 `UseableOff`/`Destroy`/`RoomRequiredObjects[替身]` 落在替身上，真物件不动；第一位领取者先把真物件移出 `RoomRequiredObjects`，原版自己的 `CheckRoomExitsReady` 随即解锁出口。最后一席在真物件上跑，原版移除它。
- **一套份额记录**（lead 决定，`src/gameplay/shares.lua`）：每个房间奖励都是 `load.shares` 里的一条记录：`share=loot|pickup`（loot = 祝福、锤子、石榴；pickup = 消耗品）、`kind=<原版奖励名>`、`seats[席].consumed`、`order`（领取顺序）、`firstClaim`（做世界部分的第一位）、`byId`（物件 id → 记录）。loot 的抽取与回执（`gameplay/boon.lua`、`hack/stock_boon.lua`）与消耗品的领取（`hack/seat_use.lua`）都只读写它；原来的 `load.boonClaims`、`useShares` 删除。每席不同奖励种类（PerfectClear 等）由 p4 在它上面加 `seats[席].kind`。
- 读回：`share share=loot|pickup kind=… id=… object=<物件> taken=<领取顺序> firstClaim=… stands=<物件是否还在>`；`reward list` 的非祝福行带 `taken=… state=available|taken`；再领读回 `already-taken`。
- 资源类消耗品写的是原版钱包 `GameState.Resources`，每席钱包属 perseat 任务。

### 12.4 过场主角与输入阻断（D047-3）

- 主语：原版使用、对话在使用者上下文里跑，演出（`FreezePlayerUnit`、镜头、动画）以发起席为主角；无主语的任务仍取代表席（P3）。
- 其他席冻结：唯一的每席输入阻断 `Game:SeatInputBlock(seat)` → `{ reasons = {cutscene=<席:对象>, talk=…}, first }`（lead 决定，审计 B #5）。`cutscene`：某席的使用任务在跑，且原版把“玩家”定住（`IsInputAllowed` 为假、`SessionMapState.PlayerMoveBlocks` 非空，或 `PlayerControlBlocks.Move` 有 H2T 以外的标志）时，所有席都被阻断。`SubmitInput` 只查它（输入置为中性，按原因计数）；snap2 `blk`（每席 false 或原因）把它带给访客，访客的本席预测据此停住（`ownSeat pausedBy=blocked:<原因>`）。dialog 合并时只需在同一函数里加 `talk`。
- 读回：`use tasks=… frozen=<是否阻断> by=<席:对象> frozenInputs=…`。

### 12.5 镜头 frame-all（`src/gameplay/camera.lua`、`src/hack/camera.lua`）

- 每个席位窗口的镜头框住所有在线存活席：本地英雄加其他存活席的英雄木偶。服务器窗口不做镜头（D078：权威不做显示）。原版调用：`LockCamera({ Ids = 各单位, Retarget = true })`（原版守卫开场同样一次框两个单位，EncounterLogic.lua:1949）与 `AdjustZoom`。
- 缩放：从房间的 `ZoomFraction` 起，只在需要时拉远：缩放 f 时视野是 1920/f × 1080/f，每席离中心不超过半视野的 80%；最远 0.5（再远读回 `fits=false`）。一席时等同原版跟随。
- 何时调用：只在状态变化时（D079，不按时间）：席位集合变化、缩放变化 ≥0.03、换房（场景）或原版演出结束（原版在这两处把镜头锁回自己的单位）。原版在导演镜头时不碰：输入阻断、界面、对话、死亡演出、离房（`hold=`）。
- 读回：访客 `view-status.txt` 的 `camera mode=frame|follow ids=… seats=… center=… spread=… fraction=… base=… fits=… applied=… why=… hold=…`；`trio camera` 并排列出两个席位窗口。

### 12.6 测试

离线：`tests/aggro.lua`（原版 Main/EnemyAILogic：固定种子下 80/20 与其余均匀、AI 任务跨 wait 保持目标、离线/倒地席不是候选、非 AI 调用只作用域、StagedAI 在目标死后继续、全员死亡才停、钩子单层）；`tests/seat_use.lua`（原版 InteractLogic/RoomLogic/PresentationBiomeO：世界对象在使用者上下文、演出期间每席阻断并进 snap2、按键取范围内最近、锤子每席一份与副本不占房、船舵走投票后以发起者跑原版、NPC）；`tests/reward_cli.lua MaxHealthDrop`（原版消耗品每席一份、首领解锁、末领移除）；`tests/camera.lua`；`tests/own_seat.lua`（`blk` 只停本席）。

实机：`tools/trio/live-p5.ps1`（见 §12.7）。

### 12.7 实机读回（trio，`tools/trio/live-p5.ps1`）

`.\tools\h2t.ps1 trio run --owner p5use --expect 30m --cmd "& .\tools\trio\live-p5.ps1 -Out <dir>"`（`-Only A,C,P,W,X,O` 只跑某几段）。每项“前态（CLI 造）→ 一个动作 → 带超时轮询的后态读回”，并读回两访客的呈现（木偶数 > 0、`viewGuard errors` 增量 0，`docs/testing.md` 第 9 条）。最终代码上两轮：run10（build a6af0fb，D078/D079 之后，视频 `p5use-20261202-073919-782646.mp4`）全部各段通过；run11（c78eb97，`share=loot` 改名后复验 P、O，视频 `p5use-20261202-074257-063931.mp4`）通过：

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| A1 选目标 | F_Combat01，`god all lock`，`env keep-one`（只剩 Brawler），`strike 2 1` | 敌人自己的 AI 做 20 次决策（轮询 `aggroEnemy decisions`） | `last=2`，席 2 占 13/20 = 0.65（规则 p=0.80，阈值 ≥0.60；run4–9 为 0.65–0.90） |
| A2 翻转 | A1 后态，`strike 1 1` | 同上 | `last=1`，席 1 占 16/20 = 0.80 |
| C 镜头 | 席 2 `teleport 2 near seat:1 200` | `teleport 2 near seat:1 2000` | 两访客窗口都 `mode=frame ids=<本地英雄,他席木偶> spread=1000,0 fraction=0.768 base=0.800 fits=true why=zoom`；服务器窗口不做镜头（D078） |
| P1 生命上限每席一份 | `loot MaxHealthDrop` + `enter F_Combat02`、`env clear` | `use 1 <物件>`；再 `use 2 <物件>` | 席 1 后：席 1 MaxHealth 30→55、席 2 仍 30、`share share=pickup … taken=1 firstClaim=1 stands=true`、`door=unlocked`；席 2 后：席 2 55、`taken=1,2 stands=false`；再领 `ERR` |
| P2 锤子每席一份（D078） | `loot WeaponUpgrade` + `enter F_Combat03`、`env clear` | `use 1 <物件>` → `wait menu 1`（选项行）→ `reward choose 1`；`use 2 <物件>` → … | `share share=loot kind=WeaponUpgrade`：席 1 得自己的锤子特质（run11 StaffExHealTrait），服务器不开选择界面，`door=unlocked`；席 2 自己抽、自己选；`taken=1,2 stands=false` |
| W1 床 | `reset new I_PostBoss01` | `use 2 DreamBed01` | `UseRecord.DreamBed01` 0→1；`use frozen=true by=2:DreamBed01`；两访客 `ownSeat pausedBy=blocked:cutscene` |
| W2 镜 | 同上 | `use 1 NightMirror01` | `UseRecord.NightMirror01` 0→1；`frozen=true by=1:NightMirror01`；两访客 `pausedBy=blocked:cutscene` |
| X1 NPC | `reset new I_PostBoss01` | `use 1 NPC_Zagreus_Past_01` | `dialogue playing=true name=ZagreusPastFirstMeeting`；任务 `seat=1 kind=object` |
| X2 笼 | `reset new H_Combat01`（门建房，笼奖励） | `use 2 <FieldsRewardCage>` | 原版 `StartFieldsEncounter` 以席 2 运行，新敌人出现 |
| X3 船舵投票（D061-1） | `reset new O_Combat01`，第一段 `env kill-all` 到下一段等船舵（指纹 `wheel=<id>`，`ShipsSteeringWheelLeft/Right` kind=vote） | `use 1 <船舵>`，`exit 2 confirm` | `exitLast door=<船舵> initiator=1 result=go reason=all_confirmed`；`useTask seat=1 kind=vote`（原版船舵以席 1 运行），新一段敌人出现 |
| O 船房清场出门 | `reset new O_Combat01`，`env clear`（`wheels=1 killAll=14`），席 1 领奖励（祝福则 `met` 后 take/choose，消耗品则 use） | `exit 1 start`，`exit 2 confirm` | `result=go`，到下一房（O_Combat05 / O_Combat07）；两访客视图跟随，`viewGuard` 增量 0 |
| 结束 | — | — | `leak/foreignWrite/caught/error/openAtRefresh/detectMismatch=0`；`Damage=seatContext>worldView>aggro>seatDown`、`GetTargetId=aggro`，每名一层；真实存档目录 `isolation.py compare` exit 0 |

过程中的失败轮（视频均已发布，task `p5use`）：

| 轮 | 结果 | 发现与处理（根源分类，D046） |
| --- | --- | --- |
| run1 | 前态失败 | 只有一个敌人时 `env keep-one` 回 `state=empty`，脚本误判（测试工具） |
| run2 | 读回缺行 | 读 `status.txt` 撞上游戏改写（测试工具：2 s 内重读） |
| run3 | C、W 读回失败 | 镜头段用走动分开两席，违反第 8 条（改用 `trio teleport`）；访客暂停读回过早（改轮询） |
| run4 | 通过（A/C/P/W） | — |
| run5 | X3 失败 | O_Combat01 进房时没有船舵：原版只在第二段 `ShipsEncounterSetup` 打开（前态改为先清第一段） |
| run6 | O 失败 | `env clear` 把第一段完成判为清场；run7 又因船舵段遭遇要等奖励被领才标记完成而超时 → 判据改为“无必杀、无等船舵、奖励已出现（或遭遇完成且出口解锁）” |
| run8、run9 | 全部通过 | run9 为合入 lang/hub 之后的复验 |
| run10、run11 | 全部通过 | D078（锤子/石榴改为份额、服务器不做镜头与选择界面）、D079（镜头只按状态）、`share=loot` 之后 |

尚未覆盖或已知局限：

- 镜（`TimeMirrorPresentation`）与床打开的是原版界面/长演出，使用任务一直 `running=true`，期间全员冻结；服务器不坐人，界面由谁、在哪个窗口关属访客界面任务（与 D061-2 结算画面同类，根源第 2 类：原版界面只有一个玩家）。
- 釜、矛、`EndRunBoon`、Hub 门在 Hub 里，`reset new` 不能进 Hub（G4 hub 任务）；它们走同一 `RunStockUse`（object）或投票（`UseEscapeDoor`、`DeathAreaSwitchRoom`），只有离线覆盖。
- 船舵段之间若有奖励（O 区多段房），`env clear` 停在段奖励出现处（这正是“清场”的读回条件），之后要先领奖才会有下一段船舵。
- 锤子/石榴的选择界面（以及祝福的）在各席窗口呈现，属 guestui；现在用 `reward choose`。商店等房间奖励以外的 loot 的 use 被拒（D078）。
- 资源类消耗品写原版钱包 `GameState.Resources`，每席钱包属 perseat。
