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

已由 `down` 任务改为席位无关的一套规则（§14）：任一席致死时，若还有在线未倒下的席，该席保留英雄表、`Health = 0` 倒下，单位留在房间里呈惰性，不再“在首席上下文里原版 `Kill`、单位销毁、下一房重建”。下面 §9.7 的 run8/run9 读回是旧路径的记录。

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

访客席倒地与 D026（旧路径，脚本 `tools/seatctx/p2-down.ps1` 已由 `tools/trio/live-down.ps1` 取代，§14）。run9（作业 JxNGF4GeD9IV，h2t-development 0be8f36 合入后，视频 `videos/p2-20261202-004357-470126.mp4`）：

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
| `primary_down` 首席倒地 | `hack/down.lua` 一套席位无关的规则（§14） |
| 出门：只有席 1 能在服务器 CLI 投票，服务器窗口按钮代席 1 | 任何名册席都可用 CLI；原版门的使用按使用者的席位；服务器窗口提示只显示、不投票 |
| 镜头、敌人选目标 | P5：第 13 节 |

原版单位那一席掉线（例如 `trio net 1 leave`）：它的单位留在世界里、不再接收输入；代表席位转给下一个在线存活席，静止值随之变化；进房屏障与出门投票只等在线席。掉线的席（任何席）单位原地冻结、不可被选中、不阻挡、不受伤，不算倒地也不复活，重连后原地恢复（`down` 任务，§14）。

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
| `seatScope`、`guestSplash` | 已在 P6 删除（见 §16） |
| `worldView` | `Damage`、`CreateProjectileFromUnit`、`SetAnimation` 等快照记录 |
| `seatDown` | `Kill`、`KillHero`、`Damage`、`Heal`（`GetTargetId` 在 P5 交给 `aggro`） |
| `aggro`（P5） | `SetAI`、`GetTargetId`、`Damage`、`IsAIActive` |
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

### 11.1 盘点方法与分类检查

`python tools/research/seat_fields.py`（约 3 秒，脚本摘要 `3bfc0b4f858fc28f…`，与 §1 相同）扫描已安装的 `Content/Scripts`（不含 `Debug`/`Test` 文件），写出 `tools/research/seat_fields.tsv`：每个候选一行，列出**全部**写入点和读取点（`文件:行:函数`）。

- 世界表候选：`CurrentRun`、`CurrentRun.CurrentRoom`（含 `Encounter`/`ChallengeEncounter`）、`MapState`、`SessionMapState`、`SessionState` 的字段，代码里至少用 4 次，且**至少 30%** 的使用在“自身英雄引用以 A 类为主”的函数里（A 类判定沿用 `hero_refs.py`，§1.1）。得 255 个。第一段用的是 70%（163 个）；第二段按 lead 第 6 项降到 30%，多出来的 92 个逐项分了类，其中 41 个随席（如 `MapState.ChargedManaWeapons`、`ManaChargeIndicatorIds`、按武器记的暴击齐射、`CurrentRun.PickedTraits`/`BannedTraits`）。
- 文件级 local 候选：文件顶层的非函数 `local`，且有函数给它赋值。得 2 个：`recentHeroDamage`、`RandomLogic.lua:38 Randoms`。
- 线程名候选（§11.8）：调度器线程名，至少用 2 次（或武器数据里的 `ThreadName`）、至少 70% 在 A 类函数里；同一函数里先赋给 local 的字面量也算。得 29 个。
- 读源码补入（不是候选、但在英雄受伤路径上）：`CurrentRun.HasMoneyShield`、`CurrentRun.DeathDefianceDamageBoonEligible`、`CurrentRoom.BloodDropBonus`、`CurrentRoom.UsedBlockDeath`，lead 第二段的 `Encounter.PlayerTookDamage`、`ChallengeEncounter.PlayerTookDamage`、`CurrentRoom.TimedBuffStartTimes`，第三段遭遇结束用到的 `MapState.ExCastCount`、`SessionMapState.SpellDodge`、`SpellSpeed`。

分类规则：

- **随席**：字段记的是某一个英雄的状态，读写它的原版函数都以 `CurrentRun.Hero` 为主语（该英雄的武器、受伤、祝福、海克斯、冲刺）。按武器名作键的表也随席：两席拿同一种武器时共用一格会互相覆盖。按 id 作键、但由该英雄的函数整表遍历或清空的表也随席。
- **世界**：按弹体、齐射、敌人 id 作键、只按 id 读写的表（id 全局唯一，在谁的上下文里读写都对）；房间与遭遇数据；作用于整个世界的效果；C 类（档案、营地、本局统计）。
- **待定**：语义依赖产品决定，或随席需要别的机制。

结果：随席 178 项（另加 5 项上一房镜像，§11.9）与 28 个线程名；世界 89 项；待定 1 项（`MapState.EquippedWeapons`，归 perseat/nativeinput）。

**按英雄特质求值的字段一律随席**（P4 返工，perseat 交接）：原版在一条语句里用英雄特质访问器（`GetTotalHeroTraitValue`、`GetHeroTraitValues`、`GetHeroTrait`、`HasHeroTraitValue`、`HeroHasTrait`）赋值的世界表字段，记的是那个英雄的值，不论使用次数都随席。现在有 4 个：`CurrentRun.NumRerolls`、`NumTalentPoints`（一夜开始 `RunLogic.lua:489-490`，被扫描漏掉：多数使用在 HUD/界面）、`CurrentRun.SpellCharge`、`MapState.LeapCritCharges`。前两个的初值是“该席英雄的特质总值”：换入一个没有存值的席时，以该席英雄为 `CurrentRun.Hero` 调原版 `GetTotalHeroTraitValue`（`Fields.heroTrait`）。访客没有塔罗等局外成长，初值多为 0，归 perseat（D058-4）。

**分类检查**（lead 第 6 项）：`python tools/research/seat_fields.py --check` 要求每个候选都已分类——随席在产品里（`src/hack/seat_fields.lua` 的 `Fields.LIST`、`Fields.TAGS`），世界/待定在 `tools/research/seat_world.tsv`（每行带理由）。原版脚本更新或新字段出现时，未分类项列为 `UNCLASSIFIED` 并退出 1；违反“按英雄特质求值的字段一律随席”规则的列为 `RULE hero-init` 并退出 1。`tests/seat_fields_check.py`（`tests/all.py` 的 `py/seat_fields_check`，local 层）跑这个检查，并证明少了一行分类时检查会失败。

### 11.2 机制

- **一处换**：`seat_context.lua` 里每一个给 `CurrentRun.Hero` 赋值的地方（任务开始/继续、`Damage` 同步作用域、C/D 守卫、静止值、`seatctx off`）都经 `setHero`。模式为 `on` 时，`Fields.switch` 先把世界里当前持有者（`owner`）的 180 个值取出来存给它，再把新英雄的值放进世界。所以一个任务从开始到 `wait`、再到继续，看到的始终是它那一席的值；另一席的任务在中间运行也只看到自己的值。
- **按容器存**：每个值按“容器表 + 字段名”存（这一房的 `MapState`、这一局的 `CurrentRun`、这一房的遭遇表、`CombatLogic` 的这份原版函数）。换入时容器还是同一张表才放回存的值，否则放原版给这个容器的初值（`MapStateInit`、`SessionMapStateInit`、`RunStateInit`、建房的 `RunLogic.lua:585` 等，逐项见 §11.3）。效果就是原版的“换房重置”对每一席都成立：换房后每席从新房的初值开始，`CurrentRun` 上的字段跨房保留，新 run 全部重来。
- **收养**：`CurrentRun.Hero` 被不是 H2T 的代码换掉（新 run、营地、检查点恢复）时，世界里的值算作那张新英雄表的（计 `adopt`）。
- **文件级 local**：经包装注册表（§10.2）挂 `CheckInvulnerabilityFrameTrigger`（主人 `seatContext`）。注册表保存原版函数，`Hooks.original` 拿到它，用 `debug.getupvalue/setupvalue` 读写 `recentHeroDamage` 这个上值；钩子在函数入口确认世界里是正在运行的英雄的值（计 `entry`）。`wait` 之后的读写由 `resume` 处的换入换出覆盖。不改原版文件。
- **关闭**：模式 `off`（或从未打开）时不换，行为与原版相同；`seatctx off` 先把世界换回原版单位那一席的值。

成本：一次换出加换入约 58 µs（luatex 5.3，180 项；第一段 130 项时约 45 µs）。按 §6 的实机切换频率（每秒约 30 次切换、每次两次换）估算，每秒约 3.5 ms、每帧约 0.025 ms。

### 11.3 随席字段（175 项）

“使用”是 `seat_fields.tsv` 里的总次数和写/读次数，全部读写点见该文件；补入项标“读源码补入”。`CurrentRoom` 的 5 项另在上一房表上随席（§11.9），不重复列出。

| 字段 | 原版出处（初值或首个写入） | 使用（写/读） | 理由 |
| --- | --- | --- | --- |
| `recentHeroDamage（文件级 local）` | `CombatLogic.lua:1904`，初值 `0` | 6（写 4，读 2） | 受击英雄的无敌帧伤害累计（`CheckInvulnerabilityFrameTrigger` 跨 `wait` 读写） |
| `CurrentRun.SurfacePenaltyCumulativeDamage` | `MetaUpgrades.lua:50`，初值 `nil` | 5（写 2，读 3） | D061-4：地表诅咒对该英雄的累计伤害 |
| `CurrentRun.TotalDamageTaken` | `RunLogic.lua:344`，初值 `0` | 10（写 3，读 7） | 该英雄本局的累计或资格 |
| `CurrentRun.SpellCharge` | `RunLogic.lua:431`，初值 `0` | 34（写 10，读 24） | 该英雄本局的累计或资格 |
| `CurrentRun.LifestealUses` | `CombatLogic.lua:1100`，初值 `nil` | 7（写 3，读 4） | 该英雄本局的累计或资格 |
| `CurrentRun.HasMoneyShield` | `CombatLogic.lua:1352`，初值 `nil` | —（读源码补入） | 该英雄本局的累计或资格 |
| `CurrentRun.DeathDefianceDamageBoonEligible` | `CombatLogic.lua:2212`，初值 `nil` | —（读源码补入） | 该英雄本局的累计或资格 |
| `CurrentRun.PickedTraits` | `RunLogic.lua:367`，初值 `{}` | 4（写 2，读 2） | 该英雄选过/禁掉的祝福，决定它以后的祝福资格（`IsTraitEligible`） |
| `CurrentRun.BannedTraits` | `RunLogic.lua:369`，初值 `{}` | 5（写 2，读 3） | 该英雄选过/禁掉的祝福，决定它以后的祝福资格（`IsTraitEligible`） |
| `CurrentRun.CurrentRoom.BloodDropCount` | `RunLogic.lua:585`，初值 `0` | 12（写 3，读 9） | 该英雄本房的计数或标志（另在上一房镜像，§11.9） |
| `CurrentRun.CurrentRoom.BloodDropBonus` | `RunLogic.lua:586`，初值 `0` | —（读源码补入） | 该英雄本房的计数或标志（另在上一房镜像，§11.9） |
| `CurrentRun.CurrentRoom.UsedBlockDeath` | `CombatLogic.lua:2306`，初值 `nil` | —（读源码补入） | 该英雄本房的计数或标志（另在上一房镜像，§11.9） |
| `CurrentRun.CurrentRoom.TimedBuffStartTimes` | `RoomLogic.lua:4309`，初值 `nil` | —（读源码补入） | 该英雄本房的计数或标志（另在上一房镜像，§11.9） |
| `CurrentRun.CurrentRoom.Encounter.PlayerTookDamage` | `CombatLogic.lua:1778`，初值 `nil` | —（读源码补入） | lead 第二段第 1 项：本遭遇该英雄受过伤（`DamageHero` 只给受伤那席记） |
| `CurrentRun.CurrentRoom.ChallengeEncounter.PlayerTookDamage` | `CombatLogic.lua:1788`，初值 `nil` | —（读源码补入） | lead 第二段第 1 项：本遭遇该英雄受过伤（`DamageHero` 只给受伤那席记） |
| `CurrentRun.CurrentRoom.InvisTargetId` | `PowersLogic.lua:5023`，初值 `nil` | 6（写 2，读 4） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.WeaponCharge` | `RoomLogic.lua:343`，初值 `{}` | 42（写 7，读 35） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.HealthBufferSources` | `RoomLogic.lua:326`，初值 `{}` | 20（写 8，读 12） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.HeroNotStopsProjectile` | `RoomLogic.lua:312`，初值 `{}` | 4（写 3，读 1） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.SprintShields` | `RoomLogic.lua:333`，初值 `0` | 8（写 3，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.BossShieldTriggers` | `RoomLogic.lua:334`，初值 `0` | 7（写 3，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.TorchFireIndex` | `RoomLogic.lua:337`，初值 `1` | 6（写 4，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.HexCooldownDodgeChance` | `RoomLogic.lua:339`，初值 `0` | 4（写 2，读 2） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HostilePolymorph` | `EffectLogic.lua:279`，初值 `nil` | 40（写 6，读 34） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.TransformArgs` | `SpellLogic.lua:1440`，初值 `nil` | 32（写 10，读 22） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.WeaponDataValues` | `WeaponLogic.lua:1363`，初值 `nil` | 18（写 6，读 12） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.ProjectileDataValues` | `WeaponLogic.lua:1391`，初值 `nil` | 15（写 6，读 9） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.ExRelativeProjectileProperties` | `WeaponLogic.lua:1377`，初值 `nil` | 11（写 5，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.BlinkDropTrail` | `EventPresentation.lua:2704`，初值 `nil` | 15（写 5，读 10） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AttachedBallProjectileId` | `PowersLogic.lua:6200`，初值 `nil` | 12（写 2，读 10） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.LeapCritCharges` | `SpellLogic.lua:2266`，初值 `nil` | 12（写 3，读 9） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.MarkedDaggerTargetId` | `WeaponLogic.lua:489`，初值 `nil` | 12（写 1，读 11） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AttachedStormProjectileIds` | `PowersLogic.lua:3023`，初值 `nil` | 11（写 5，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AttachedStormProjectileId` | `WeaponLogic.lua:239`，初值 `nil` | 7（写 1，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AttachedStormTargetId` | `PowersLogic.lua:6203`，初值 `nil` | 8（写 2，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.CastStorms` | `PowersLogic.lua:2958`，初值 `nil` | 10（写 3，读 7） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.SprintStorms` | `PowersLogic.lua:3008`，初值 `nil` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.LavaProjectiles` | `PowersLogic.lua:1919`，初值 `nil` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.DaggerBlockShieldActive` | `PowersLogic.lua:4107`，初值 `nil` | 9（写 4，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.DaggerCharges` | `CombatLogic.lua:3598`，初值 `nil` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.DaggerCharging` | `WeaponLogic.lua:477`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.MarkDaggerEnemyId` | `WeaponLogic.lua:485`，初值 `nil` | 9（写 4，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.MarkedTargetId` | `WeaponLogic.lua:2274`，初值 `nil` | 9（写 1，读 8） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.MarkEnemyId` | `WeaponLogic.lua:2269`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.ThrowWeaponInterval` | `PowersLogic.lua:5297`，初值 `nil` | 9（写 5，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.PlayerAlphaFlags` | `EventPresentation.lua:3140`，初值 `nil` | 8（写 4，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.SprintShieldFx` | `PowersLogic.lua:3141`，初值 `nil` | 7（写 1，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.SprintShieldTrait` | `PowersLogic.lua:3140`，初值 `nil` | 4（写 1，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.BossShieldFx` | `RoomLogic.lua:2835`，初值 `nil` | 6（写 1，读 5） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.CrowdCharmedEnemy` | `PowersLogic.lua:3371`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.UsedBlockDeath` | `CombatLogic.lua:2305`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.ClearCastWeapons` | `EffectLogic.lua:651`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.ClearCastPrimed` | `PowersLogic.lua:1824`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.FrenzyHits` | `PowersLogic.lua:6686`，初值 `nil` | 5（写 1，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.LobCharge` | `WeaponLogic.lua:1643`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.SpellFireOnRelease` | `SpellLogic.lua:1685`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.FrenzyPropertyChanges` | `EffectLogic.lua:1394`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HexMoveSpeedPropertyChanges` | `SpellLogic.lua:363`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.HexSpeedPropertyChanges` | `SpellLogic.lua:2131`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.KeepsakeSpeedPropertyChanges` | `PowersLogic.lua:5890`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.TimeSlowSpeedPropertyChanges` | `SpellLogic.lua:1369`，初值 `nil` | 5（写 1，读 4） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.MiasmaPropertyChanges` | `EffectLogic.lua:775`，初值 `nil` | 4（写 1，读 3） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.OverheatSpeedPropertyChanges` | `EffectLogic.lua:1307`，初值 `nil` | 4（写 1，读 3） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.ManaChargeIndicatorIds` | `RoomLogic.lua:313`，初值 `{}` | 73（写 3，读 70） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.ChargedManaWeapons` | `RoomLogic.lua:336`，初值 `{}` | 24（写 7，读 17） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.CritVolleys` | `PowersLogic.lua:4136`，初值 `nil` | 13（写 5，读 8） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `MapState.ManaChargeIndicatorData` | `CombatPresentation.lua:4351`，初值 `nil` | 12（写 1，读 11） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.ShowManaChargeIndicator` | `CombatPresentation.lua:4348`，初值 `nil` | 9（写 6，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AdditionalMarkIds` | `WeaponLogic.lua:514`，初值 `nil` | 11（写 4，读 7） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.AdditionalTargetIds` | `WeaponLogic.lua:513`，初值 `nil` | 9（写 5，读 4） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.CastArmDisable` | `RoomLogic.lua:314`，初值 `{}` | 6（写 3，读 3） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `MapState.TemporaryHealthBufferSources` | `RoomLogic.lua:344`，初值 `{}` | 6（写 4，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `MapState.BloodDrops` | `RoomLogic.lua:317`，初值 `{}` | 6（写 4，读 2） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `MapState.LastBlinkTimeUnmodified` | `RoomLogic.lua:338`，初值 `0` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.OriginMarkers` | `RoomLogic.lua:362`，初值 `{}` | 33（写 10，读 23） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.TorchOrbitIds` | `RoomLogic.lua:375`，初值 `{}` | 15（写 6，读 9） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.LobLock` | `RoomLogic.lua:377`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层 |
| `SessionMapState.SpecialLock` | `RoomLogic.lua:378`，初值 `{}` | 7（写 4，读 3） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.BlinkLock` | `RoomLogic.lua:379`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层 |
| `SessionMapState.CastLock` | `RoomLogic.lua:380`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层 |
| `SessionMapState.SuitLock` | `RoomLogic.lua:381`，初值 `{}` | 5（写 3，读 2） | 该英雄的武器锁层 |
| `SessionMapState.ChargeStageManaSpend` | `RoomLogic.lua:382`，初值 `{}` | 8（写 5，读 3） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.TimedBuff` | `RoomLogic.lua:387`，初值 `0` | 7（写 3，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.TimedBuffStartTimes` | `RoomLogic.lua:388`，初值 `{}` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SpellMultiuseCount` | `RoomLogic.lua:391`，初值 `0` | 8（写 4，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.BlockWeaponFailedToFire` | `RoomLogic.lua:411`，初值 `{}` | 10（写 9，读 1） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.DifferentOmegaVolleys` | `RoomLogic.lua:419`，初值 `{}` | 24（写 9，读 15） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.DifferentOmegaProjectileIds` | `RoomLogic.lua:420`，初值 `{}` | 28（写 16，读 12） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.PendingStageManaRefund` | `RoomLogic.lua:424`，初值 `{}` | 5（写 3，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.MaxChargeStageReached` | `RoomLogic.lua:426`，初值 `{}` | 5（写 3，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.HitSimSlowOverride` | `RoomLogic.lua:428`，初值 `{}` | 7（写 3，读 4） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.SprintBonusVolleys` | `RoomLogic.lua:434`，初值 `{}` | 16（写 10，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.BlockStagedCharge` | `RoomLogic.lua:438`，初值 `{}` | 10（写 8，读 2） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.AutoMagnetizeIds` | `RoomLogic.lua:441`，初值 `{}` | 7（写 3，读 4） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.DarkSide` | `RoomLogic.lua:445`，初值 `{}` | 5（写 3，读 2） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.MapSpeedMultiplier` | `RoomLogic.lua:451`，初值 `1` | 23（写 11，读 12） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.TempArmorPresentation` | `RoomLogic.lua:457`，初值 `{}` | 6（写 3，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.TempArmorPresentationOut` | `RoomLogic.lua:458`，初值 `{}` | 5（写 4，读 1） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.SprintActive` | `WeaponLogic.lua:101`，初值 `nil` | 22（写 5，读 17） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SprintStartTime` | `WeaponLogic.lua:104`，初值 `nil` | 7（写 1，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SprintStartEventsFired` | `WeaponLogic.lua:103`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SprintSoundId` | `PowersLogic.lua:1884`，初值 `nil` | 8（写 3，读 5） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.SprintWeaponSoundId` | `WeaponLogic.lua:107`，初值 `nil` | 8（写 3，读 5） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.SprintBonusCharge` | `MetaUpgradeLogic.lua:691`，初值 `nil` | 8（写 4，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.WaitUntilAutoSprintInput` | `WeaponLogic.lua:207`，初值 `nil` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.EndAutoSprintThread` | `WeaponLogic.lua:163`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.TargetedEnemies` | `WeaponLogic.lua:2563`，初值 `nil` | 26（写 6，读 20） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.BlockSpellCharge` | `SpellLogic.lua:770`，初值 `nil` | 19（写 17，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.DrinkCritCharges` | `PowersLogic.lua:2103`，初值 `nil` | 14（写 4，读 10） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.DaggerCritTicks` | `PowersLogic.lua:4162`，初值 `nil` | 12（写 2，读 10） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.SpellWorldReadyFx` | `SpellLogic.lua:586`，初值 `nil` | 12（写 6，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.LaserSpellDown` | `SpellLogic.lua:1868`，初值 `nil` | 11（写 3，读 8） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.LaserHitTargets` | `SpellLogic.lua:1831`，初值 `nil` | 4（写 2，读 2） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.SuitCost` | `WeaponLogic.lua:2567`，初值 `nil` | 10（写 4，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SuitBlockGraphic` | `WeaponLogic.lua:2496`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.CancelSuitExBlinkForce` | `WeaponLogic.lua:297`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ExistingMissileTargetId` | `WeaponLogic.lua:2404`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SupaySoundId` | `PowersLogic.lua:6616`，初值 `nil` | 10（写 4，读 6） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.EmpoweredEx` | `WeaponLogic.lua:1860`，初值 `nil` | 8（写 2，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.TorchExSpecial` | `WeaponLogic.lua:1909`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.TorchPrimaryCacheDirty` | `TraitLogic.lua:604`，初值 `nil` | 6（写 5，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.TorchSpecialCacheDirty` | `TraitLogic.lua:603`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.CauseOfDeathOverride` | `KeepsakeLogic.lua:465`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.BlockDeathCauseOfDeath` | `CombatLogic.lua:2321`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.BlockDeathCauseOfDeathDisplay` | `CombatLogic.lua:2322`，初值 `nil` | 5（写 4，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.LastHeroDamage` | `SpellLogic.lua:2411`，初值 `nil` | 7（写 1，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.LastSpeedChange` | `PowersLogic.lua:1098`，初值 `nil` | 7（写 2，读 5） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.MagnetismMultiplier` | `WeaponLogic.lua:1648`，初值 `nil` | 7（写 2，读 5） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SpellInProgress` | `SpellLogic.lua:1786`，初值 `nil` | 7（写 4，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SpellUsed` | `SpellLogic.lua:389`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.InsideCastSpeedPropertyChanges` | `PowersLogic.lua:514`，初值 `nil` | 6（写 1，读 5） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |
| `SessionMapState.LastCastProjectileId` | `MetaUpgradeLogic.lua:313`，初值 `nil` | 6（写 1，读 5） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.LastCastProjectileVolley` | `MetaUpgradeLogic.lua:314`，初值 `nil` | 4（写 1，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.LastHestiaProjectileId` | `PowersLogic.lua:1660`，初值 `nil` | 4（写 1，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.DeactivatePerfectDamageBonus` | `PowersLogic.lua:5228`，初值 `nil` | 5（写 3，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.LowHealthPresentation` | `EventPresentation.lua:452`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ValidEffects` | `SpellLogic.lua:667`，初值 `nil` | 5（写 2，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ActiveSkullImpulse` | `PowersLogic.lua:5287`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ThrowWeaponDeferred` | `WeaponLogic.lua:1614`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.CumulativeManaRegen` | `PowersLogic.lua:6695`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.NextPerfectChargeTimeStart` | `WeaponLogic.lua:1813`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.NextPerfectChargeTimeEnd` | `WeaponLogic.lua:1814`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.OlympianBoonCountBoost` | `PowersLogic.lua:3133`，初值 `nil` | 4（写 1，读 3） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.PoseidonRegeneration` | `SpellLogic.lua:473`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.PoseidonSprintSpent` | `PowersLogic.lua:1897`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ShivaMaxStackPresentation` | `EffectLogic.lua:1232`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ReverseBurn` | `SpellLogic.lua:2471`，初值 `nil` | 4（写 2，读 2） | 该英雄海克斯的反向灼烧；读点 `HandleBurnTicks` 在施加者的灼烧任务里（§11.12 实机核实） |
| `SessionMapState.DrinkCritVolleys` | `RoomLogic.lua:422`，初值 `{}` | 18（写 8，读 10） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.LeapCritVolleys` | `RoomLogic.lua:431`，初值 `{}` | 18（写 8，读 10） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.DrinkCritProjectileIds` | `RoomLogic.lua:423`，初值 `{}` | 11（写 5，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.LeapCritProjectileIds` | `RoomLogic.lua:432`，初值 `{}` | 11（写 5，读 6） | 按武器名记的该英雄武器状态；两席同武器时共用一格会互相覆盖 |
| `SessionMapState.ManaDropId` | `PowersLogic.lua:1957`，初值 `nil` | 17（写 6，读 11） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.DrinkDropId` | `PowersLogic.lua:2058`，初值 `nil` | 17（写 6，读 11） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.QueuedEnemies` | `WeaponLogic.lua:2382`，初值 `nil` | 13（写 5，读 8） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.ManaIndicatorCustomColor` | `WeaponLogic.lua:2531`，初值 `nil` | 12（写 5，读 7） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.ManaIndicatorCustomHSV` | `WeaponLogic.lua:2532`，初值 `nil` | 12（写 5，读 7） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.LastExMove` | `PowersLogic.lua:5828`，初值 `nil` | 12（写 5，读 7） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.CurrentExProjectile` | `PowersLogic.lua:5360`，初值 `nil` | 12（写 3，读 9） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.ReadiedMassiveAttacks` | `RoomLogic.lua:389`，初值 `{}` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ArmCast` | `MetaUpgradeLogic.lua:322`，初值 `nil` | 9（写 3，读 6） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.SpellHealWindow` | `RoomLogic.lua:413`，初值 `0` | 9（写 5，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.CurrentExAttachedProjectiles` | `PowersLogic.lua:5362`，初值 `nil` | 7（写 4，读 3） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.ThrowWeaponCharged` | `WeaponLogic.lua:1559`，初值 `nil` | 6（写 2，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.LifeOnKillRecord` | `RoomLogic.lua:414`，初值 `{}` | 6（写 2，读 4） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.ConsecutiveMissileHits` | `RoomLogic.lua:429`，初值 `{}` | 5（写 3，读 2） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.ConsecutiveMoonBeamHits` | `RoomLogic.lua:430`，初值 `{}` | 5（写 3，读 2） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.InvalidRepeatCastIds` | `PowersLogic.lua:4397`，初值 `nil` | 5（写 3，读 2） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.SuitChargedAttackIds` | `RoomLogic.lua:421`，初值 `{}` | 5（写 3，读 2） | 按 id 作键，但由该英雄的函数整表遍历或清空 |
| `SessionMapState.OverrideProjectileStartColor` | `SpellLogic.lua:1819`，初值 `nil` | 4（写 2，读 2） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.OverrideProjectileColorName` | `SpellLogic.lua:1821`，初值 `nil` | 4（写 2，读 2） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.OverrideProjectileColor` | `SpellLogic.lua:1820`，初值 `nil` | 4（写 2，读 2） | 挂在该英雄单位上的弹体、障碍物、指示器、音效或特效句柄 |
| `SessionMapState.CastAttachTriggered` | `MetaUpgradeLogic.lua:315`，初值 `nil` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.BulletCount` | `RoomLogic.lua:463`，初值 `1` | 4（写 3，读 1） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionMapState.NextPoseidonManaActiveTime` | `PowersLogic.lua:1813`，初值 `nil` | 4（写 2，读 2） | 该英雄的一次性状态、计数或进行中标志 |
| `SessionState.PropertyChangeList` | `RoomLogic.lua:119`，初值 `{ WeaponChanges = {}, ProjectileChanges = {}, EffectChanges = {} }` | 33（写 3，读 30） | 施加在 `CurrentRun.Hero` 单位上的属性变化或标志，撤销时按它还原 |

### 11.4 世界与待定（`tools/research/seat_world.tsv`）

| 项 | 原版出处 | 使用（写/读） | 分类 | 理由 |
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
| `Randoms（文件级 local）` | `RandomLogic.lua:54 RandomInit` | 6（写 1） | 世界 | 世界随机序列（RandomLogic.lua:38）；每席的独立随机已有私有随机流（D001/D025） |
| `PolyphemusBoulderManager（线程名）` | `EncounterLogic.lua:1495:OnAllEnemiesDead` | 2 | 世界 | 遭遇的落石管理线程（RoomLogic.lua:5460），遭遇结束时由 OnAllEnemiesDead 设置 |
| `SessionMapState.MarkImages` | `CombatLogic.lua:3361` | 22（写 9，读 13） | 世界 | 按敌人 id 记的标记图像，敌人清理时移除 |
| `SessionMapState.ElapsedTimeMultiplierIgnores` | `CombatLogic.lua:4621` | 22（写 19，读 3） | 世界 | 调度器按线程名查的表；随席线程名经元表映射回基名（§11.8） |
| `MapState.AggroedUnits` | `CombatLogic.lua:4060` | 20（写 4，读 16） | 世界 | 按敌人 id 记 |
| `SessionMapState.LockCameraMotion` | `CombatPresentation.lua:1624` | 16（写 3，读 13） | 世界 | 镜头锁（D 类镜头，归 P5） |
| `SessionMapState.AmmoVolleys` | `PowersLogic.lua:4538` | 15（写 5，读 10） | 世界 | 按齐射 id 记 |
| `SessionMapState.WeaponsDisabled` | `UILogic.lua:569` | 15（写 1，读 14） | 世界 | 界面打开时整体禁用武器（UILogic DisableWeapons） |
| `SessionMapState.SkipEncounterIds` | `EventPresentation.lua:3239` | 13（写 2，读 11） | 世界 | 跳过遭遇的演出物件 |
| `SessionMapState.DestroyRequests` | `CombatLogic.lua:3314` | 12（写 8，读 4） | 世界 | 待销毁物件 id 队列 |
| `SessionMapState.HandlingDeath` | `DeathLoopLogic.lua:51` | 11（写 2，读 9） | 世界 | 原版死亡流程进行中（KillHero，C 类；每席倒地由 down.lua 处理） |
| `CurrentRun.ActiveBounty` | `RunLogic.lua:457` | 36（写 1，读 35） | 世界 | 本局悬赏（C 类） |
| `CurrentRun.Cleared` | `DeathLoopLogic.lua:231` | 30（写 4，读 26） | 世界 | 本局通关（C 类） |
| `CurrentRun.BountyCleared` | `BountyPresentation.lua:147` | 10（写 2，读 8） | 世界 | 悬赏通关（C 类） |
| `CurrentRun.PlayedTrueEnding` | `PresentationBiomeI.lua:2465` | 5（写 2，读 3） | 世界 | 真结局（C 类剧情） |
| `MapState.WeaponKits` | `WeaponShopLogic.lua:979` | 10（写 2，读 8） | 世界 | 营地武器台物件 |
| `SessionMapState.FirstHitRecord` | `CombatLogic.lua:3182` | 9（写 5，读 4） | 世界 | 按齐射/弹体 id 记 |
| `SessionMapState.CastAttachedProjectiles` | `MetaUpgradeLogic.lua:312` | 9（写 3，读 6） | 世界 | 按弹体 id 记 |
| `SessionMapState.OccupiedSpawnPoints` | `PowersLogic.lua:1958` | 9（写 5，读 4） | 世界 | 被掉落物占用的刷新点（世界） |
| `CurrentRun.CurrentRoom.Encounter.InProgress` | `CombatLogic.lua:1777（只读）` | 8（写 0，读 8） | 世界 | 遭遇是否进行中 |
| `SessionMapState.InfiniteDeathDefiance` | `PresentationBiomeI.lua:876` | 8（写 1，读 7） | 世界 | 守卫阶段给所有英雄的无限抵死（PresentationBiomeI.lua:876） |
| `SessionMapState.ManaUrnIds` | `PowersLogic.lua:5066` | 8（写 2，读 6） | 世界 | 按召唤物 id 记 |
| `CurrentRun.DamageTakenFromRecord` | `CombatLogic.lua:1820` | 7（写 3，读 4） | 世界 | 本局统计（结算画面，C/D）；每席统计归 perseat |
| `MapState.TauntTargetIds` | `CombatLogic.lua:2856` | 7（写 4，读 3） | 世界 | 按敌人 id 记 |
| `CurrentRun.ResourcesGained` | `ResourceLogic.lua:28` | 7（写 2，读 5） | 世界 | 本局资源统计；每席资源归 perseat（D058） |
| `CurrentRun.CurrentRoom.SpentRerolls` | `InteractLogic.lua:1330` | 7（写 2，读 5） | 世界 | 本房重掷花费；每席资源归 perseat（D058） |
| `CurrentRun.BlockedKeepsakes` | `KeepsakeLogic.lua:1207` | 7（写 4，读 3） | 世界 | 档案信物（C 类）；访客局外成长归 perseat |
| `SessionMapState.ExSwordRecord` | `PowersLogic.lua:2343` | 7（写 4，读 3） | 世界 | 按敌人 id 记 |
| `CurrentRun.CurrentRoom.TempHealth` | `CombatLogic.lua:1397` | 6（写 1，读 5） | 世界 | lead 决定：暂按世界；脚本里找不到授予点 |
| `SessionMapState.PresentationQueue` | `CombatLogic.lua:1536` | 6（写 4，读 2） | 世界 | 每帧演出队列 |
| `MapState.GroupHealthWaiters` | `EnemyAILogic.lua:5623` | 6（写 3，读 3） | 世界 | 按敌人 id 记 |
| `MapState.ProjectileSounds` | `CombatLogic.lua:3703` | 6（写 3，读 3） | 世界 | 按弹体 id 记 |
| `CurrentRun.CurrentRoom.SpawnThreads` | `DeathLoopLogic.lua:13` | 6（写 4，读 2） | 世界 | 遭遇刷怪线程名 |
| `CurrentRun.SpecialInteractRecord` | `GiftLogic.lua:145` | 6（写 2，读 4） | 世界 | 本局互动统计（C 类） |
| `CurrentRun.CurrentRoom.Encounter.RewardsToRestore` | `GiftLogic.lua:40` | 6（写 3，读 3） | 世界 | 遭遇数据 |
| `SessionState.PoseidonExCastTarget` | `PowersLogic.lua:6173` | 6（写 3，读 3） | 世界 | 按弹体 id 记 |
| `CurrentRun.CurrentRoom.Encounter.ActiveEnemyCap` | `PowersLogic.lua:1158` | 6（写 2，读 4） | 世界 | 遭遇数据 |
| `SessionMapState.TimeSlowSoundId` | `SpellLogic.lua:1244` | 5（写 1，读 4） | 世界 | 世界时停的循环音效（与 TimeSlowActive 同属世界） |
| `MapState.OilPuddleIds` | `EnemyAILogic.lua:6506` | 5（写 2，读 3） | 世界 | 地图油池物件 |
| `CurrentRun.CurrentRoom.Encounter.EncounterType` | `EventPresentation.lua:3706（只读）` | 5（写 0，读 5） | 世界 | 遭遇数据 |
| `CurrentRun.CurrentRoom.Encounter.GroupHealth` | `CombatLogic.lua:1583（只读）` | 4（写 0，读 4） | 世界 | 遭遇数据 |
| `SessionMapState.ActiveGiftableUseTarget` | `UILogic.lua:232` | 4（写 2，读 2） | 世界 | 当前可送礼的使用目标（界面/交互，B/D 类，归 P5） |
| `CurrentRun.WeaponsFiredRecord` | `CombatLogic.lua:3196` | 4（写 2，读 2） | 世界 | 本局统计（C 类） |
| `CurrentRun.CurrentRoom.BiomeStartRoom` | `EncounterLogic.lua:428（只读）` | 4（写 0，读 4） | 世界 | 房间数据 |
| `CurrentRun.PoseidonDoubleRewardCount` | `EventPresentation.lua:3198` | 4（写 2，读 2） | 世界 | 本局统计 |
| `CurrentRun.HealthRecord` | `HealthLogic.lua:77` | 4（写 2，读 2） | 世界 | 本局统计 |
| `CurrentRun.ActualHealthRecord` | `HealthLogic.lua:78` | 4（写 2，读 2） | 世界 | 本局统计 |
| `SessionMapState.SprintBonusProjectiles` | `MetaUpgradeLogic.lua:677` | 4（写 4，读 0） | 世界 | 按弹体 id 记 |
| `CurrentRun.CurrentRoom.HighValueBreakableIds` | `RoomLogic.lua:2552` | 4（写 2，读 2） | 世界 | 房间可破坏物 |
| `CurrentRun.CurrentRoom.Encounter.HoldKillPresentationForUnitDeaths` | `PresentationBiomeH.lua:6（只读）` | 4（写 0，读 4） | 世界 | 遭遇数据 |
| `SessionMapState.FiredChillKill` | `RoomLogic.lua:415` | 4（写 2，读 2） | 世界 | 按敌人 id 记 |
| `MapState.EquippedWeapons` | `CombatLogic.lua:2417` | 62（写 18，读 44） | 待定 | 原版只在给原版单位装备武器时填（EquipPlayerWeapon，UpgradeLogic.lua:815）；访客席的武器由原生装备（P2），随席需要每席武器装备（D058-4）。两席现在拿同一把法杖，共用这张表结果正确 |

第一段表外的待定项，第二段已按 lead 决定处理：`PlayerTookDamage` 随席（§11.10），命名线程随席（§11.8），跨房携带与遭遇开始的每英雄部分对每席各执行一次（§11.9），`ReverseBurn` 随席并实机核实（§11.12），`CurrentRoom.TempHealth` 按世界（lead 第 5 项：脚本里找不到授予点，暂按世界）。

### 11.5 读回

- `h2t.ps1 seatctx fields [seat] [key ...]`、`trio seatctx fields ...`：每席一行，列出点名的字段，不点名时列出不在原版初值的字段；末行是状态行。
- 状态行（`seatctx status`、`status.txt`）：`seatFields fields=180 tags=28 owner=<世界当前属于哪一席> swaps=<换的次数> adopt=<收养> reset=<换入时按新容器给初值的次数> entry=<文件级 local 的函数入口> seatTags=<按席改名的调度调用> locals=ok|missing:<名字>`；`seatContextCounters` 里另有 `encounterStartSeat`、`heroEventSeat`（§11.9、§11.10）。`locals=missing` 表示原版函数里找不到该上值（脚本改版），此时该项不换。
- `trio hurt <席> <n> [<席> <n> ...]`：同一服务器步内依次原版 `Damage`，每次回读 `before/after/frame`，最后回读各席 `recent=`（`recentHeroDamage`）。
- 测试包（D029）：`trio rerolls <席> <数> [...] | rerolls read`（该席上下文里原版 `AddRerolls`；读回各席 `NumRerolls` 与该席英雄的 `GetTotalHeroTraitValue("RerollCount")`）、`trio mana <席> <差> [...]`（该席上下文里原版 `ManaDelta`，同一步）、`trio burn <席> <层> [...] | burn read`（第 n 对在第 n 个必杀敌人上、该席上下文里原版 `ApplyBurn`；读回各敌人 `BurnEffect` 层数）、`trio seatfield <席> <字段> <true|false|nil|数>`（在该席上下文里写一个随席字段，前态用）。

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
| 原版回魔（§11.8） | 两席在各自上下文里花魔，原版 `ManaRegen` 同时跑：两席各 +6（2.05 s）；对照组（线程名不分席）席 2 +0 |
| 线程名规则 | 列出的名字、持有特质的 `<特质>`/`<特质>HUD`/`<特质>Final` 随席；世界名不变；`ElapsedTimeMultiplierIgnores` 带后缀的名字读到基名的项 |
| 受伤标志（§11.10） | 原版 `DamageHero` 只给受伤那席记 `Encounter`/`ChallengeEncounter.PlayerTookDamage` |
| 上一房（§11.9） | 两席各在原版 `CarryOverBloodDropBonus` 里读到自己上一房的 `BloodDropCount`（3 与 7），并各自清零 |
| 换房携带 | `LeaveRoom` 前其他席的 `TimedBuffStartTimes` 进入它自己的下一房值 |
| 遭遇开始 | 原版 `StartEncounterEffects` 一次，另一席在自己上下文里跑每英雄部分：两席 `HitShields`、`SpellUsed` 都重置，席 2 的特质 `OnEncounterStartFunction` 只为席 2 运行一次 |
| 遭遇结束（§11.9） | 原版 `EndEncounterEffects` 一次（席 1），席 2 的每英雄部分在它上下文里：两席各自的“按遭遇计次”特质用完被移除；只有持有海克斯闪避增益的席 2 被撤回闪避；两席 `ExCastCount` 归零；`encounterEndSeat=1` |
| 漂移检测（§11.13） | `--check` 对 20 个依据函数逐个比对摘要，全部一致；复制的原版脚本里给 `EndEncounterEffects` 加一行，`--drift` 报出该函数并退出 1 |
| 遭遇给英雄的授予（§11.10） | 原版 `AddTraitToHeroSource SurfacePenalty` 在席 1 的任务里运行一次：两席都持有诅咒、各自累计；`AwardContractTrait`：两席都得契约 |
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

### 11.8 线程名随席（lead 第二段第 2 项）

根源（第 2 类）：原版调度器用一个线程名（tag）标识“那个英雄”的线程，全世界只有一个名字空间。两席同时回魔时，后一席的 `ManaRegen` 看到 `ManaRegenStartup` 已有线程就返回（`ManaLogic.lua:307`），只有一席回魔（§9.8）。

机制：`seatContext` 经注册表挂调度器的七个取线程名的函数——`wait`、`waitUnmodified`、`SetElapsedTimeMultiplier`（第 2 个参数），`SetThreadWait`、`HasThread`、`killTaggedThreads`、`hurryUpWaitingThreads`（第 1 个参数）。正在运行的是席位英雄、且名字是英雄线程名时，名字加上 `@seat<n>`。所以同一席的等待、查询、终止互相对得上，两席互不干扰；世界线程（敌人 AI、遭遇、房间线程）名字不变。

英雄线程名：
- `Fields.TAGS`（扫描得到的 29 个候选里 28 个；`PolyphemusBoulderManager` 是遭遇线程，归世界）：

| 线程名 | 使用 | 首个使用 |
| --- | --- | --- |
| `EncounterInvulnerabilityFalloff` | 11 | `EffectLogic.lua:62` EncounterInvulnerableFalloffWarning |
| `PoseidonRegeneration` | 9 | `SpellLogic.lua:486` PotionPoseidonDrops |
| `RepeatCastThread` | 7 | `PowersLogic.lua:4239` DropOriginMarker |
| `RepeatWeaponThread` | 7 | `PowersLogic.lua:4262` DropOriginMarker |
| `IdleManaRegen` | 6 | `ManaLogic.lua:444` IdleManaRegen |
| `ManaRegenInterval` | 6 | `ManaLogic.lua:245` ManaDelta |
| `RepeatSpecialThread` | 6 | `PowersLogic.lua:4250` DropOriginMarker |
| `SupayAttackAutofire` | 6 | `PowersLogic.lua:6323` TorchPrimaryAutofire |
| `TorchRepeatDetonationThread` | 6 | `PowersLogic.lua:5365` HandleAttachRecord |
| `SupaySpecialAutofire` | 5 | `PowersLogic.lua:6483` TorchSpecialAutofire |
| `ChargeInterval` | 4 | `SpellLogic.lua:2642` SpellRegen |
| `LaserHoldDuration` | 4 | `SpellLogic.lua:1890` LaserSpellForceRelease |
| `ManaRegenStartup` | 4 | `KeepsakeLogic.lua:519` ManaOverTimeRefund |
| `SpellTransformTimer` | 4 | `SpellLogic.lua:1502` SpellTransform |
| `DashWeapon` | 3 | `WeaponLogic.lua:236` CheckDashManeuverEnd |
| `DropStoredAmmoHero` | 3 | `CombatLogic.lua:5252` DropStoredAmmoHero |
| `MovingManaRegen` | 3 | `ManaLogic.lua:426` MovingManaRegen |
| `PoisonGasThread` | 3 | `CombatPresentation.lua:3088` HitBySmokeTrapWeaponPresentation |
| `PoseidonManaInterval` | 3 | `PowersLogic.lua:1807` PoseidonIntermittentClearCast |
| `WeaponTimeSlow` | 3 | `CombatLogic.lua:4915` EndWeaponSlowMotion |
| `CastCircleRegen` | 2 | `ManaLogic.lua:405` CastCircleManaRegen |
| `DaggerBlockShield` | 2 | `EventPresentation.lua:2861` DaggerBlockActivePresentation |
| `DemeterSprintThread` | 2 | `PowersLogic.lua:3012` DemeterSprintBlast |
| `LaserHoldDurationFalloff` | 2 | `SpellLogic.lua:1863` LaserSpellFire |
| `NoSuitTarget` | 2 | `WeaponLogic.lua:2665` SuitSeekThread |
| `SpeedModifierFalloff` | 2 | `CombatLogic.lua:147` RecordSpeedModifier |
| `TorchExEmpower` | 2 | `WeaponLogic.lua:1853` TorchExEmpowerSetup |
| `SuitFireThread` | 1 | `WeaponData_Suit.lua:365` data |

- 由该英雄持有的特质名构成的名字：`<特质>`（`MassiveAttackSetup`、`RemoveHealthBufferOnDelay`）、`<特质>HUD`（`ActivateTraitAfterDelay`）、`<特质>Final`。
- `SessionMapState.ElapsedTimeMultiplierIgnores` 的键由原版用基名写入，表上加元表：带后缀的名字读到基名的项（`Fields.ensureIgnores`）。

离线：§11.6“原版回魔”“线程名规则”。实机：§11.12 M。

### 11.9 上一房、换房携带、遭遇开始（lead 第二段第 3 项）

根源（第 2 类）：原版有几处在一次世界步骤里替“那个英雄”做事，只对一个英雄执行。

- **上一房**：`CurrentRoom` 的随席字段同时在原版 `GetPreviousRoom(CurrentRun)` 的表上随席（自动生成 5 项镜像）。每席自己的房间初始化（P2 的 `roomSetup` 跑 `StartRoom` 上下文的特质设置）里，原版 `CarryOverBloodDropBonus`（`PowersLogic.lua:903`）读到的是这一席上一房的 `BloodDropCount`。
- **换房携带**：`LeaveRoom`（代表席守卫）在调用原版前，把其他每个在线席自己的 `SessionMapState.TimedBuffStartTimes` 放进它对 `door.Room` 的值（`Fields.CARRY`，即 `RoomLogic.lua:4308` 的每英雄那一半）；新房里该席自己的 `RestoreLastRoomKillBuff` 读到它。
- **遭遇开始**：原版 `StartEncounterEffects` 照常运行一次（遭遇开始时间、跳过遭遇的演出、使魔、`EncounterStart` 通知），以正在运行的英雄为主语；然后它的每英雄部分（`RoomLogic.lua:2798-2866`：`HitShields`、`SpellUsed`、特质的遭遇开始武器/效果/函数、守卫护盾、守卫预伤）对其他每个在线席在该席上下文里各执行一次（`Ctx.encounterStartForHero`，与 P2 `roomSetup` 同样按段复刻）。法术提示演出是 D 类，不重复。计数 `encounterStartSeat`。

- **遭遇结束**（第三段）：原版 `EndEncounterEffects`（`RoomLogic.lua:2869`）照常运行一次；它的每英雄部分（激光按住的清理、清该英雄的 `MiasmaSlow` 与 `KillDamageBonus`、`UpdateHeroTraitDictionary`、`ExCastCount`、海克斯闪避/移速增益的撤回、特质的遭遇结束函数、守卫护盾与按守卫/按遭遇计的次数、衰减类信物值、到期特质的移除、`CheckChamberTraits`、结束海克斯变身、`UsedBlockDeath`）对其他每个在线席在该席上下文里各执行一次（`Ctx.encounterEndForHero`，计 `encounterEndSeat`）。留给那一次原版调用的：召唤物与魔力瓮清理、协助弹体、典籍、使魔事件、档案信物的进度（`AdvanceKeepsake` 写 `GameState`，C 类）、`EncounterOverride`；HUD（`TraitUIUpdateText`、`RecreateLifePips`、`EncounterEndPresentation`、信物到期演出）是 D 类，由该席自己的窗口显示。为此 `MapState.ExCastCount`、`SessionMapState.SpellDodge`/`SpellSpeed` 补入随席（每局用不到 4 次，扫描门槛以下）。

### 11.10 受伤标志随席，遭遇/房间给英雄的授予对每席各一份

- **受伤标志**（lead 第二段第 1 项 A）：`Encounter.PlayerTookDamage`、`ChallengeEncounter.PlayerTookDamage` 随席（容器是这一房的遭遇表）。原版 `DamageHero` 只在受伤那席的上下文里写。读这两个标志决定奖励种类的地方（`SpawnPerfectClearRoomReward`、`HandleChallengeLoot`）每席求值一次、写入每席份额（第 1 项 B，§11.14）；挑战开关的 `LootDrops` 每席一份（原第 1 项 C）也在 §11.14 做（lead 决定）。
- **遭遇/房间给英雄的授予**（lead 追加，D061-4）：原版遭遇/房间事件表里有 3 个函数替“那个英雄”授予东西，只在运行事件的任务的英雄上执行一次：`AddTraitToHeroSource`（地表开局 `OpeningGeneratedN` 的诅咒 `SurfacePenalty`，`EncounterData_Opening.lua:34`）、`AwardContractTrait`（守卫遭遇的 `InfernalContractBoon`，`EncounterData_Boss.lua:1590`）、`CheckBiomeStateStart`（区域起始房的区域状态特质，`RoomDataF.lua:801`、`RoomDataN.lua:372`）。`seatContext` 挂这三个函数（`Ctx.HERO_EVENTS`）：原版照常运行一次；之后其他每个在线席在自己上下文里得到自己那份——`AddTraitToHero(args)`（等待与演出只播一次）、整个 `AwardContractTrait`、区域状态的每英雄部分（去掉旧区域状态特质、加上原版刚选的那个）。计数 `heroEventSeat`。这 3 个是扫描事件表（`EncounterData*`、`RoomData*`、`EncounterSets` 里的 `FunctionName`）、找函数体作用于 `CurrentRun.Hero` 的结果；其余命中的（`KillHero`、`SetupHeroForEnding`、`SpawnRoomReward`、`TriggerPostBossEvents` 等）属 C 类或奖励份额。

### 11.11 仍待定

- `MapState.EquippedWeapons`：原版只在给原版单位装备武器时填（`EquipPlayerWeapon`，`UpgradeLogic.lua:815`）；访客席的武器由原生装备（P2）。随席需要每席武器装备（D058-4）；现在两席拿同一把法杖，共用这张表结果正确。

### 11.13 原版漂移检测（第三段，第 3 类根源的防护）

H2T 有几处按段复刻原版代码（P2 `roomSetup`、`encounterStartForHero`、`encounterEndForHero`、`HERO_EVENTS` 的每席部分、`Fields.CARRY`、`stock_reward` 的 `OnUsed` 处理体），或依赖原版函数的精确形状（调度器线程名的参数位置、`resume`/`dispatch`/`thread` 的调用形状、`recentHeroDamage` 这个上值名）。原版脚本改版后这些地方不会报错，只会悄悄与原版不一致。

`Fields.RETAIL_BASIS`（`src/hack/seat_fields.lua`）逐项记下所依据的原版函数（文件、函数名、源码摘要：从 `function <名>(` 到第一个行首 `end` 的各行去掉行尾空白后的 sha256 前 16 位；`OnUsed{` 这类块到第一个行首 `}`）和跟随它的 H2T 代码。`python tools/research/seat_fields.py --check` 逐个重算摘要，不一致时报 `DRIFT: <文件> <函数> recorded <旧> now <新>: compare with <H2T 代码>` 并退出 1（`--drift <scripts>` 只跑这一部分）。对照原版改动、改好 H2T 代码后，把新摘要写回 `RETAIL_BASIS`。

`tests/seat_fields_check.py`（`py/seat_fields_check`）证明：已安装脚本各项（现 31 项，含 §11.14 的 4 项）一致；复制的脚本里改动一个函数时，检查点名该函数并失败。

### 11.12 第二段实机读回（trio，`tools/seatctx/p4b-live.ps1`）

`.\tools\h2t.ps1 trio run --owner p4 --expect 15m --cmd "& .\tools\seatctx\p4b-live.ps1 -Out <dir>"`。

| 测试 | 前态（CLI 造） | 动作 | 后态读回 |
| --- | --- | --- | --- |
| M 两席同时回魔 | `F_Combat02` 清场、god lock；两席 `trait add ManaOverTimeMetaUpgrade`（原版 `ManaRegenSetup`，每秒 6）、魔力满 | `trio mana 1 -40 2 -40`（同一步，各在自己上下文里原版 `ManaDelta`） | 两席同时回魔：run1 6.1/s 与 6.1/s，run2 5.7/s 与 6.1/s（线程名不分席时只有一席回魔，§11.6 对照组） |
| T 受伤标志 | `F_Combat03` 遭遇进行中、god off、满血 | `trio hurt 2 5` | `Encounter.PlayerTookDamage` 席 1 nil、席 2 true；访客 HUD 30 / 25 |
| B 反向灼烧 | 同房、god lock；`trio seatfield 2 ReverseBurn true`、席 1 nil | `trio burn 1 20 2 20`（同一步，各在自己上下文里原版 `ApplyBurn`） | run1：席 1 的敌人衰减到 0 层，席 2 的敌人增长到 269 层；run3：席 2 的敌人 53→103→136 层后被灼烧打死。灼烧任务由引擎的效果触发器开始，触发器指名了施加者，任务以施加者为上下文（读到施加者的 `ReverseBurn`） |
| S2 地表开局诅咒 | `reset new N_Opening01 --preset P2`（原版 `OpeningGeneratedN`）、god lock；席 1 领开局祝福（遭遇等这次拾取才开始，`WaitUntilPickup`）；两席都无诅咒 | `env clear` | 遭遇结束、原版 `AddTraitToHeroSource` 给席 1，钩子给席 2：两席都持有 `SurfacePenalty`（`heroEventSeat=1`），两席诅咒各自计数 1 / 1 |

每项都读回两访客 `viewGuard errors` 增量 0 与 HUD（docs/testing.md 第 9 条）。

各轮（视频均已发布）：

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| run1 `p4-20261202-061658` | M、T、B 通过；S2 失败 | 前态没先领开局祝福，遭遇不开始，`env clear` 超时 |
| run2 `p4-20261202-063726` | M、T、S2 通过；B 失败 | 席 2 的敌人被增长的灼烧打死，2.5 s 后读到 0；改为每 0.25 s 采样 |
| run3 `p4-20261202-065906` | **全部通过**（exit 0） | M 6.0/s 与 6.0/s；B 每 0.25 s：席 1 的敌人 0 层，席 2 的敌人 53→103→136 层后死亡；S2 两席都带诅咒、各计 1；不变量 `leak/foreignWrite/openAtRefresh/detectMismatch/caught/error` 全 0；存档目录一致 |
| 第三段 run1（视频 p4 第三段） | **全部通过**（exit 0） | 读回全部改为轮询（D079）。M 两席各 4.3/s（“回魔开始”轮询的解析写错，窗口含原版 1 s 冷却，已修）；B 席 1 的敌人 20→4、席 2 的 20→36；S2 两席都带诅咒；每次清场的遭遇结束 `encounterEndSeat=2`（原版一次 + 席 2 的每英雄部分），不变量 0 |
| 返工 run3（视频 p4 返工） | **全部通过**（exit 0） | 新增 R1：前态 `seatfield NumRerolls` 席 1 4、席 2 1，动作 `trio rerolls 1 -1 2 3`（同一步原版 `AddRerolls`），后态 3 / 4（共享时都是 7）；R2：`reset new N_Opening01` 后两席 `NumRerolls` 都等于各自英雄的 `GetTotalHeroTraitValue("RerollCount")`（本预设两者都是 0，不同总值的情形只在离线测试里）。M 回魔开始后各 6.2/s；其余同上 |

### 11.14 奖励种类每席求值、挑战开关产物按席份额（第 1 项 B，含原 1C；`src/hack/reward_kinds.lua`）

根源（第 2 类）：原版按“那个玩家”的状态决定奖励——完美通关挑战里受过伤，开箱得安慰奖而不是开关的奖励；任何挑战里受过伤就没有 `LootDrops`（`HandleChallengeLoot`，`EventLogic.lua:506-536`）；完美通关遭遇的房间奖励同理（`SpawnPerfectClearRoomReward`，`RewardLogic.lua:460-466`）。受伤标志已随席（§11.10），但决定只在运行它的那个上下文里做一次，结果套给所有席；挑战开关的产物还是散落物，谁先拿归谁（宝石榴被 D078 拒绝）。机制：决定在每个在线席的上下文里各求值一次（`Game:SeatRewardKinds`；决定条件抄自原版，列入 `RETAIL_BASIS`），世界里每个奖励仍是一个物件，每席对它各有一份，份额种类记在 p5use 的统一份额记录里（`gameplay/shares.lua` 的 `record.kinds[seat]`；`Shares.NONE` = 该席没有这份；`Shares.kind`/`otherKind`/`waiting` 读它）。

- **挑战开关**（注册表主人 `rewardKind` 挂 `HandleChallengeLoot`）：原版只跑一次——开箱者没受伤就以开箱者运行，否则以没受伤的最小号席运行（正常奖励与掉落按原版生成），全都受过伤则以开箱者运行（原版原样，安慰奖）。原版生成的物件（运行前后 `MapState.ActiveObstacles`/`LootObjects` 之差）登记为份额：开关奖励物的每席种类为“该席的决定”（受伤席 = 安慰奖），每个 `LootDrops` 物对受伤席为 `none`。战利品（宝石榴 `StackUpgrade`）是 loot 份额（`Stock.register`：`stock_boon` 的份额从“房间唯一的 `boonOffer`”推广为任意已登记的 loot 物，`Stock.offers`/`offerOf`/`offerFor`），消耗品是 pickup 份额（D062 每席一份）。正式数据里的完美通关开关只有宝石榴（3/4）与最大生命（1/4）；金币（`GushMoney`）和治疗没有物件，仍按原版给运行的那一席。
- **房间奖励**（挂 `SpawnPerfectClearRoomReward`）：任一席挣到正常奖励 → 原版 `SpawnRoomReward` 的正常分支；全是安慰奖 → 原版原样（`ChangeReward`）。每席种类在奖励物生成前按遭遇记下（`Shares.decide`），该遭遇奖励的记录取走（`Shares.new` 的 `fields.encounter`）。**这条路在正式数据 v1.143476 里走不到**：只有基类遭遇 `PerfectClear` 的事件表含它，没有房间列这个遭遇，唯一子类 `PerfectClearChallenge` 覆盖了事件表。只做离线验证（lead 决定，不为它造实机前态）。
- **领取**：种类与奖励物相同的席照 p5use 的路走（祝福/宝石榴：自己的选项；消耗品：替身上的原版使用，最后一席拿物件本身）。种类不同的席（安慰席）在其上下文里对一个隐形替身跑原版消耗品使用：替身上按原版 `SpawnRoomReward` 造房间消耗品的方式造出该席的种类（`Game:SeatKindItem`：`CreateConsumableItem`、`IgnorePurchase`、`ApplyConsumableItemResourceMultiplier`，倍率是该席的），再由 `RunStockUse` 跑 `OnUsed` → `UseConsumableItem`（`Game:UseOwnKind`）。`none` 席被拒绝（“has no share”），也不计入等待。首个领取释放房间要求；最后一份领完后物件离开（消耗品按 `UseConsumableItem` 的移除，loot 走 `allClaimed`）。loot 份额对安慰席不掷选项（`Stock.share`），`reward list` 给它一行 `seatKind=<种类> object=<物件>`；loot 的世界部分（`LastReward`、`LootPickups`、开门）在第一次 loot 领取时做（`reward.lootClaimed`）。
- **读回**：status 的 `rewardKinds decision=HandleChallengeLoot switch=<id> kinds=<席:种类> drops=<席:yes|none> opener=<席> runsAs=<席> spawned=<名:id:loot|pickup,...>`（房间奖励：`kinds=... spawned=<物|retail> object=<id>`），份额行 `share ... kinds=... got=<席:所得,...>`。
- **离线**：`lua/reward_cli StackUpgrade challenge`、`MaxHealthDrop challenge`（原版 `HandleChallengeLoot`、真实 `LootDrops`：席 2 受伤并开箱 → 以席 1 运行；席 2 领安慰奖 +1 HP、在其上下文里，没有掉落份额；席 1 领宝石榴（选项、升级它持有的祝福）或最大生命，再领掉落；物件在最后一份后离开）、`StackUpgrade challenge-all`（两席受伤：原版安慰物，各领一次）；`perfect-clear`/`perfect-clear-all` 三项覆盖房间奖励这条路；`lua/seat_use` 的挑战开关检查（治疗型：以席 1 运行，治疗席 1）。
- **实机**（`tools/seatctx/p4c-live.ps1`，§11.15）：真实内容——前态解锁挑战开关咒语（`trio state set WorldUpgradeChallengeSwitchesExtra1`）、`trio enter` 走房间到区域深度 ≥ 5、`trio challenge perfectclear`（测试包：下一次 `enter` 的房间带原版房间标志 `ForcePerfectClearSwitch`）进 `F_Combat03`，原版 `HandleSecretSpawns` 生成开关；清房、席 1 领房间祝福、席 1 开始挑战、席 2 在挑战中受伤、清挑战；动作：席 2 开箱。
- **仍属呈现的缺口**：受伤时原版把挑战目标标为失败（`MarkObjectiveFailed "PerfectClear"`）和开关上的安慰图标，是世界 HUD，各席看到的一样；每席目标状态属 D 类呈现。

### 11.15 1B 实机读回（trio，`tools/seatctx/p4c-live.ps1`）

`.\tools\h2t.ps1 trio run --owner p4 --expect 20m --cmd "& .\tools\seatctx\p4c-live.ps1 -Out <dir>"`。

| 步 | 前态（CLI 造） / 动作 | 后态读回（第 6 轮） |
| --- | --- | --- |
| 前态 | `trio state set` 解锁 `WorldUpgradeChallengeSwitchesExtra1`；`trio enter` 走 F_Combat02/04/05/… 到区域深度 5；`trio challenge perfectclear`、`trio loot MaxHealthDrop`、`trio enter F_Combat03`；`trio trait 1 add ApolloWeaponBoon`；清房、席 1 领房间奖励；等开关 `ReadyToUse`（原版 `DoUnlockRoomExits` 在解锁演出后才设）；`trio use 1 <开关>` 开始挑战；`god 2 off` + `trio hurt 2 5`；反复 `env clear` 直到挑战 `Completed` | 原版 `HandleSecretSpawns` 生成 `PerfectClearChallengeSwitch_MaxHealth`（区域深度 6，遭遇 `PerfectClearChallengeF`）；`ChallengeEncounter.PlayerTookDamage` 席 1 false、席 2 true；开关 `ReadyToUse=true`；HP 55 / 25 |
| O 开箱 | `trio use 2 <开关>`（席 2 开箱，原版 `UseChallengeSwitch` → `HandleChallengeLoot` 在其上下文） | `kinds=1:MaxHealthDrop,2:RoomRewardConsolationPrize drops=1:yes,2:none opener=2 runsAs=1 spawned=MaxHealthDrop:<id>:pickup`；份额行 `kinds=1:MaxHealthDrop,2:RoomRewardConsolationPrize`；席 2 的 `reward list` 行 `seatKind=RoomRewardConsolationPrize object=MaxHealthDrop`（本轮 5 % 的 `GiftDrop` 掉落没出） |
| C2 | `trio reward take 2 <id>` | 席 2 HP 25→26（原版安慰奖在其上下文），席 1 不变，席 2 无新特质；`got=2:RoomRewardConsolationPrize stands=true` |
| C1 | `trio reward take 1 <id>` | 席 1 HP 55→80（`MaxHealthDrop` +25，它是最后一份，拿物件本身）；`got=2:RoomRewardConsolationPrize,1:MaxHealthDrop stands=false` |

每步读回两访客 `viewGuard errors` 增量 0 与 HUD（55/25 → 55/26 → 80/26，docs/testing.md 第 9 条）；不变量 `leak/foreignWrite/caught/error/openAtRefresh/detectMismatch` 全 0；存档目录一致。开关类型由房间种子决定，本前态两次都抽到最大生命型；宝石榴（loot 份额）的路径由离线 `lua/reward_cli StackUpgrade challenge` 覆盖。

各轮（视频均已发布，task p4）：

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| 1 | 失败 | 前态改的是遭遇实例的事件表，原版 `StartEncounter` 跑共享 `EncounterData` 的；并查出 `SpawnPerfectClearRoomReward` 在正式数据里不可达 → lead：只离线验证，挑战开关走真实内容 |
| 2 | 失败 | 脚本把 `trio state get` 的 JSON 结果当哈希表读 |
| 3 | 失败 | 原版已生成开关；前态 `trio met` 无回读 → 改用消耗品房间奖励与 `trait add` |
| 4 | 失败 | 只等了 `ExitsUnlocked`，开关的 `ReadyToUse` 更晚 |
| 5 | 失败 | `env clear` 在挑战敌人生成前返回 → 清到原版标记完成为止 |
| 6 | **全部通过**（exit 0） | 见上表 |

## 12. 每席输入封锁（P7，combat-risk M1/R2）

模块 `src/hack/seat_block.lua`（Game 的一部分，只在权威端），注册表主人 `seatBlock`（优先级 70，在 `talk` 之内：对话任务的封锁先由对话路线拦下，记为该席的 talk）。

### 12.1 根源（三类）

- **原版机制不支持**：原版只有一个玩家。`AddInputBlock`/`RemoveInputBlock` 是引擎全局的命名封锁（引擎 `IsInputAllowed` 读它）；`TogglePlayerMove`、`ToggleCombatControl`、`ClearCombatControlBlock`、`AddControlBlock`/`RemoveControlBlock` 在 `SessionMapState.PlayerMoveBlocks`/`PlayerControlBlocks` 记账后调引擎 `ToggleMove`/`ToggleControl`；`FreezePlayerUnit`/`UnfreezePlayerUnit` 由它们组成（`UILogic.lua:848-881`）。一席被抓（`EnemyAILogic.lua:6121`、`PresentationBiomeN.lua:14`）、拾取（`PowersLogic.lua:1976`）、催眠（`EffectLogic.lua:264`）、死亡抗拒（`CombatLogic.lua:2284`）都封住“那个玩家”。
- **实现太 hack**（已修）：H2T 的两条输入通道（`guest_input.lua`、`host_input.lua`）提交前查引擎 `IsInputAllowed`，于是任何一席的封锁拒绝所有席（`stock input blocked`）。
- **需求矛盾**：无。世界演出全员冻结按 D081-3。

### 12.2 机制

| 调用位置 | 记到 | 引擎 |
| --- | --- | --- |
| 有席位主语的任务（`CurrentRun.Hero` 是某席英雄：席位上下文 P1/P5，触发器指名的受害者、AI 瞄准的席、交互者） | 该席 | 只有该席是原版单位那一席（`Game:StockSeat`）时调原版 |
| C 类全员入口（`Part.ALL_ENTRIES`）内，及其中 `thread` 发起的任务 | 全员（含之后才绑定的席） | 调原版（原版单位那一席也在其中） |
| 没有席位（无 run、英雄不是任何席） | 不记 | 原版照常 |

- 键：`input:<名>`、`move:<flag>`、`control:<控件>:<flag>`；原因 `stock:<名或 flag>`。引擎与原版记账只反映原版单位那一席：该席对某键的持有**开始/结束**时才调原版（集合语义，同名重复添加只算一次）。
- **按名移除**（原版常在别的任务里移除，如波吕斐摩斯死亡时 `CleanupEnemy` 在击杀者上下文里移除抓取封锁，`CombatLogic.lua:3389`）：在全员入口内 → 从所有席移除；否则该席自己持有 → 只移除该席；否则有全员持有 → 移除全员持有；否则从所有持有它的席移除（计 `removeOther`）。没有任何席持有（H2T 安装前或无席位时加的）→ 原样调原版。
- `RemoveInputBlock({ All = true })`（`Debug.lua`、测试 reset）清掉所有席的命名封锁并调原版。移动/控件封锁是原版每图状态，`SessionMapState` 换新（每次载图）时一并清掉（计 `mapReset`）；命名封锁是引擎状态，跨载图保留（`MapLoad` 在载图前加、载图后移除）。
- `Game:SeatInputBlock(seat)` = talk + `stock:*`（+ p5use 的 cutscene）：`stop`（全部输入中性：命名封锁、对话）、`move`（移动封锁或 `Move` 控件）、`buttons`（只封了攻击类控件、仍可移动，如死亡抗拒 `CombatControlsDefaults` 不含 `Move`）。`Game:SubmitInput` 按它把输入变中性或去掉对应位（`Part.blockedState`）。**两条通道不再查引擎 `IsInputAllowed`**；只有原版手柄采样器的绑定仍读引擎值（`Game:InputAllowed` = `Game:EngineInputAllowed`）。
- 原版自己的 `IsInputAllowed` 读者（`WeaponLogic.lua:119` 自动冲刺、使魔跟随、礼物、`PowersLogic.lua:6503` 等）在某席任务里得到该席的答案（`Game:SeatInputAllowed`：该席 `stop` 为假；原版单位那一席再与引擎值相与）；全员入口内与无席位时读引擎。
- snap2 `hud[席].blk` = 该席全部原因（排序的字符串列表，`talk`、`cutscene`、`stock:<名>`，最多 16 个）；`hud[席].bmv = true` 表示仍可移动（只封了攻击）。访客本地英雄在 `blk` 存在且没有 `bmv` 时停在权威位置（`ownSeat pausedBy=blocked`）；访客 `view-status.txt` 的 `seatHud` 行读回 `blk=`、`bmv=`。

### 12.3 C 类全员入口（由原版脚本生成）

`python tools/research/input_block_entries.py [<Scripts>]` 按规则从原版脚本生成，`--check` 与 `Part.ALL_ENTRIES` 比对，不一致退出 1（`tests/input_block_entries_check.py` 证明：已安装脚本一致；复制的脚本里新加一个会封锁输入的击杀演出报 `MISSING`，去掉一个已列入口的封锁报 `EXTRA`）。

- 规则（combat-risk R7/M5 的出处都是守卫/小首领的世界演出）：`EnemyData_*.lua` 里 `OnDeathFunctionName` 以 `KillPresentation` 结尾的值、`TransitionFunction` 的值、`FunctionName` 以 `StageTransition(EM)` 结尾的值，保留函数体（直接或经另一个保留项）调用了输入封锁原语的。
- 生成 15 个：`ChronosKillPresentation`、`CrawlerMiniBossKillPresentation`、`ErisKillPresentation`、`GenericBossKillPresentation`、`HecateKillPresentation`、`InfestedCerberusKillPresentation`、`PrometheusKillPresentation`、`ScyllaKillPresentation`、`TyphonHeadKillPresentation`、`ZagreusKillPresentation`、`ChronosPhaseTransition`、`TyphonFakeDeathTransition`、`TyphonHeadStageTransition`、`TyphonHeadStageTransitionEM`、`ZagreusDeathDefiancePresentation`。
- 流程 4 个（手列，检查存在且封锁输入）：`BossIntro`（守卫开场）、`LastKillPresentation`（遭遇最后一击）、`LeaveRoom`（换房，`MapLoad`）、`LoadMap`。
- 不列入：`StartRoom` 的入场演出（P3 归原版单位那一席的每房设置，访客席由 H2T 在其旁出生，进房屏障 D036 另管）；对话（talk 路线）；p5use 的交互演出（cutscene）。
- 只管输入封锁。入口内对英雄的其他原语（无敌、免推、清效果、传送）对每席执行是 M5，不在本项。

被复刻语义的原版函数（`TogglePlayerMove`、`ToggleCombatControl`、`ClearCombatControlBlock`、`AddControlBlock`、`RemoveControlBlock`、`FreezePlayerUnit`、`UnfreezePlayerUnit`）的源码摘要记在 `Fields.RETAIL_BASIS`（§11.13），原版改动时 `seat_fields.py --check` 报漂移。

### 12.4 读回

- 权威 `status.txt`：`seatBlock inAll=… last=… addSeat=… addAll=… remove=… removeOther=… engine=… allEntry=… allThread=… mapReset=…`，`seatBlockHold all|seat<n> <键,…>`；对话行里的 `seatInputBlock 2:stock:ZeusManaPickup neutralInputs=<n>`。
- 测试包 `seatblock`（`tools/testpkg/seat_block.lua`，`trio seatblock`）：`status`；`<席>|all add|remove <名>`（在该席上下文 / 全员入口内执行原版 `AddInputBlock`+`FreezePlayerUnit`，即原版 `ZeusManaPickup` 的开头与结尾）；`engine add|remove input|move|control <名>`（越过所有钩子直接调引擎原语，用于原生层实测）；`clear [席]`。

### 12.5 离线验收

`tests/seat_block_stock.lua`（已安装原版脚本，原版调度器；引擎是记录命名封锁、`ToggleMove`、`ToggleCombatControl` 的替身）：

| 测试 | 结果 |
| --- | --- |
| 钩子单层 | 9 个原语与入口各一层；热更 3 次后同一分发器、单层；`AddInputBlock` 顺序 `talk,seatBlock` |
| 席 2 被抓（原版 `PolyphemusPickup` 抓英雄分支 + `PolyphemusPlayerGrabApply/ClearPresentation`，在席 2 上下文） | 席 2 `stock:PolyphemusPlayerGrab,stock:PolyphemusPlayerPreGrab`、输入中性；席 1 输入原样到达通道；引擎零调用；席 2 任务里原版 `IsInputAllowed` 为假、席 1 任务里为真；抓取结束、清除演出后席 2 恢复 |
| 席 1（原版单位那一席）被抓 | 引擎被封、席 2 照常；清除后引擎解除 |
| 跨席移除 | 席 2 被抓，席 1 上下文里原版 `CleanupEnemy` 按名移除 → 席 2 解除，`removeOther` +1 |
| 原版 `MatiHypnosisApply/Clear`（席 2 触发器上下文） | 只有席 2，解除对称 |
| 拾取对（`AddInputBlock`+`FreezePlayerUnit`，席 2） | 原版记账（原版单位那一席的）不变、引擎不变；`Unfreeze` 后恢复；同样在席 1 上则进原版记账与引擎 |
| 原版 `CheckLastStand`（最终克洛诺斯无限抗拒，席 2） | 抗拒期间席 2 `stock:LastStand`、可移动、攻击位被去掉，席 1 无；结束后解除，引擎不变 |
| 全员入口：原版 `GenericBossKillPresentation`（在击杀者席 2 的上下文里） | 两席都 `stock:GenericBossKillPresentation`，且都封过 `stock:BossKill` 控件，引擎被封；演出结束两席与引擎都解除 |
| 全员入口内发起的线程 | 之后加的封锁仍对全员 |
| 同名的本席与全员持有、`RemoveInputBlock{All}`、换图 | 本席移除不动全员持有；All 清空；新 `SessionMapState` 清掉移动/控件封锁 |
| snap2 | `blk`/`bmv` 合法、编解码往返；席 2 本地英雄暂停，只封攻击的席不暂停 |
| 测试包命令 | 各子命令的读回与引擎状态 |
| 通道 | 引擎有全局封锁时空闲席照常提交；中性/去位规则 |

`tests/dialogue.lua` 的 `hud.blk` 断言随协议改为原因列表。

### 12.6 原生层实测与实机读回（trio，`tools/seatctx/p7-live.ps1`）

`.\tools\h2t.ps1 trio run --owner p7 --expect 15m --cmd "& .\tools\seatctx\p7-live.ps1 -Out <dir>"`。前态：`enter F_Combat01`、`env clear`、`god all lock`、`teleport 2 near seat:1 300`、`seatblock clear`，再给每席找一个空闲时能走动的方向（第 1 轮席 2 被放在墙边）。“移动探针” = `trio input <席> ±1 0 0.6`，按状态读回：访客脚本结束（`ownInput active=false`）且服务器回执追上（`appliedSeq >= sentSeq`）后比较服务器位置，|dx| ≥ 60 为移动。

**原生层结论（引擎全局封锁对两种采样器）**：

| 动作（越过 H2T 钩子直接调引擎） | 原版单位那一席（原版手柄采样器） | 访客席（原生访客采样器） |
| --- | --- | --- |
| `AddInputBlock({ Name })`（`engineInputAllowed=false`） | 停（dx=0） | **不停**（dx=305） |
| `ToggleMove({ Enabled = false })` | 停（dx=0） | **不停**（dx=315） |
| `ToggleControl({ Names = { "Move" } })` | 不停（dx=297） | 不停（dx=324） |

所以引擎的输入封锁与移动封锁只作用于原版单位那一席；访客席的封锁必须由 H2T 路由执行（`Game:SubmitInput` 按 `SeatInputBlock` 变中性），这正是本项的做法。P7 之前访客席被冻住，完全是因为 H2T 通道自己查了 `IsInputAllowed`（第 3 类）。`ToggleControl` 的 `Move` 名对移动无效：原版 `FreezePlayerUnit` 停移动靠的是同时调用的 `TogglePlayerMove`。攻击类控件的 `ToggleControl` 未实测（读回只有位置），访客席的攻击位同样由 H2T 去掉。

| 测试 | 前态 | 动作 | 后态读回（第 2 轮，视频 `p7-20261202-091013-544849.mp4`） |
| --- | --- | --- | --- |
| A2 | 两席空闲 | `seatblock 2 add ZeusManaPickup`（席 2 上下文里原版 `AddInputBlock` + `FreezePlayerUnit`） | `seatInputBlock 2:stock:ZeusManaPickup`、`engineInputAllowed=true`；席 2 探针 dx=0、输入中性 +95；席 1 探针 dx=370；访客 2 `seatHud blk=stock:ZeusManaPickup`、`pausedBy=blocked`，访客 1 `blk=none` |
| R2 | A2 之后 | `seatblock 2 remove ZeusManaPickup`（原版 `RemoveInputBlock` + `UnfreezePlayerUnit`） | 无持有、引擎放开；席 2 dx=333；访客 2 `blk=none` |
| A1 | 两席空闲 | `seatblock 1 add ZeusManaPickup` | `engineInputAllowed=false`（引擎随原版单位那一席）；席 1 dx=0、中性 +95；席 2 dx=369；访客 1 暂停、访客 2 不暂停 |
| R1 | A1 之后 | `seatblock 1 remove ZeusManaPickup` | 引擎放开；席 1 dx=342 |
| C | 两席空闲 | `seatblock all add BossTest`（全员入口内） | 两席 `stock:BossTest`，两席 dx=0（中性 +186/+185），两访客都暂停；`all remove` 后两席 dx=360/306 |

每项都读回两访客木偶 18、`viewGuard errors` 增量 0、本席误差 0（阈值 96）；不变量 `leak/foreignWrite/openAtRefresh/detectMismatch/caught/error` 全 0；`hooks` 行 `AddInputBlock=talk>seatBlock`、`LeaveRoom=seatContext>seatBlock`、`thread=seatBlock`；真实存档目录一致（`isolation.py compare` exit 0）。

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| run1 `p7-20261202-082239` | 席 1、全员入口、引擎随席 1 都对；席 2 全部读回作废 | 席 2 被传送到墙边，探针一直往墙推，空闲时也不动；脚本改为先给每席找能走的方向 |
| run2 `p7-20261202-091013`（合入 presence 之后的代码，三实例因 STATE_SCHEMA 重启） | **全部通过**（exit 0） | — |

## 13. 选择型规则、每席 use、过场主角、镜头（D047 P5）

### 13.1 敌人选目标（`src/gameplay/aggro.lua`、`src/hack/aggro.lua`）

用户规则（问题图）：高概率攻击最近一次攻击它的席，低概率选其他人。实现：

- **决策点** = 原版 `GetTargetId`（EnemyAILogic.lua:5372，各 AI 函数每轮调用一次）。候选 = 在线、英雄在本房、存活（未死、HP>0）、未被按住倒地、可被瞄准（`UntargetableFlags` 为空；都不可瞄准时取全部存活席）的席。
- **选择**：只有一个候选 → 它；最近一次伤害它的席（`Damage` 钩子记录 `AttackerTable`/`AttackerId` 对应的席）是候选 → 概率 `config.aggroLastAttacker`（默认 0.8）选它，否则在其他候选中均匀选；没人打过它 → 最近的候选（原版 `GetClosest`）。随机数用私有 Park–Miller 流（D001/D025：不动世界随机序列），`aggro seed <n>` 可固定。
- **AI 任务跟随目标**：`SetAI` 钩子标记“这个协程是该敌人的 AI 任务”（原版所有 AI 都以 `thread(SetAI, name, enemy)` 开始）。在该任务里做出的决策用 `Ctx.retask` 把任务的席位上下文设为所选席，跨 `wait` 保持到下一次决策，所以 AI 函数里 98 处 `CurrentRun.Hero` 读取（距离、角度、视线、`TargetPlayer`）都指向目标；不在 AI 任务里的调用（受伤敌人的 `OnDamagedFireProjectiles`，PowersLogic.lua:89）只在一次同步作用域里按所选席调用。`seatctx off` 时把原版返回的原版英雄 id 换成所选席的单位 id。
- **全员倒地才停**：原版 `StagedAI`（每阶段开头 `CurrentRun.Hero.IsDead` 即停，5605）与 `IsAIActive`（5783）只看“那个英雄”。retask 过的 AI 任务在继续时若目标已不存活，交给存活的代表席（`aiFollowLive` 计数）；`IsAIActive` 在上下文是已死席而仍有存活席时以代表席询问（`activeLive`）。所以只要还有一席站着，守卫与普通敌人都不停；全员倒地（原版单位那一席最终走原版 `Kill`）才停。
- `Down.target`（P3 的“倒地席改打最近存活席”）删除：倒地席本来就不是候选。
- 读回（`status.txt`、`trio aggro status|clear|seed`）：`aggro p=0.80 decisions=… attacker=… other=… closest=… only=… scoped=… mapped=… activeLive=…`；每个敌人一行 `aggroEnemy id=… last=<最近攻击者席> hits=… decisions=… picks=<规则选择按席> targeted=<原版答案是该席单位的次数按席>`。

### 13.2 每席 use（`src/hack/seat_use.lua`，M0 G6，D037）

`Game:SeatUse(seat, target)` 是唯一入口：CLI `use <席> [对象id|原版名]`（`trio use`）、该席窗口的 Use 键（输入帧 Use 位 → `PushInput` → `SeatUse(seat)`）、`reward take` 都走它。`target` 为空 = 按键：该席英雄 `InteractDistance`（缺省 200）内最近的可用对象；显式目标不看距离。候选：`MapState.ActiveObstacles`、`LootObjects`、`ActiveEnemies` 里有原版用法（`OnUsedFunctionName` 或 `OnUseEvents`）且引擎 `IsUseable` 的对象，加上可用的出口门。`use list <席>` 列出候选、种类与距离。

| 种类 | 对象 | 做什么 |
| --- | --- | --- |
| share | 本房的 loot 奖励：祝福、锤子（WeaponUpgrade）、石榴（StackUpgrade） | 打开该席自己的份额（`reward take`），`reward choose` 授予（D078：服务器不开原版选择界面） |
| door | 出口门 | 发起/加入 D039 投票 |
| vote | 跨图或开夜的使用（D061-1）：船舵 `ShipsSteeringWheel*`（`OnUseEvents UseShipWheel*`）、`UseEscapeDoor`、`DeathAreaSwitchRoom`、`UseDreamRunDoor` | 发起/加入同一个 D039 投票；通过或到点时由发起者在其上下文里跑原版使用（`Game:VoteTargetCheck`，`CarryExitVote`）。船舵只在原版提供时算（`MapState.ShipWheels[id].ReadyToUse`，`ShipsEncounterSetup` 设；进房时中央船舵默认可用、到该函数才关，那一刻不是选择，run19） |
| pickup | 房间必需的免费消耗品（D062，`UseConsumableItem`） | 每席一份，见 12.3 |
| loot | 其余 loot（商店、额外奖励） | 拒绝：它的原版使用会在服务器上开选择界面（D078） |
| object | 其余一切：床、镜、笼、`EndRunBoon`、釜、NPC（`UseNPC`）、商店物品 | 一次，在使用者上下文里跑原版 |

原版 `OnUsed` 处理体（InteractLogic.lua:303-353：RecordUse、OnUseEvents、OnUsedGameStateRequirements、DisableOnUse、UseSound、语音、`CallFunctionName(OnUsedFunctionName, usee, args, user)`、NotifyName）只有一份实现 `Game:RunStockUse(seat, object, kind)`：在该席作用域里 `thread` 起原版任务，任务保持该席上下文（D047-3：使用者是它引出的一切的主语，演出也是）。任务被记录（`useTask … running ok error`）。dialog 的 NPC 分支合并时收敛到它（lead 决定）。

### 13.3 非祝福奖励每席一份（D062）

每份由原版在该席上下文授予；物件留到所有在线席都领完：

- **loot（祝福、锤子、石榴，lead 决定、D078）**：与祝福同一份额：在该席上下文里用原版 `SetTraitsOnLoot`（私有随机流）抽该席自己的选项，`reward choose` 用原版授予——祝福与锤子 `AddTraitToHero`，石榴（`StackOnly`）`IncreaseTraitLevel` 升该席自己持有的特质（UpgradeChoiceLogic.lua:958-962）。服务器不开 `OpenUpgradeChoiceMenu`；选择界面由各席窗口呈现（guestui）。原来服务器侧的“未跟踪原版菜单 + 按按钮”路径与 `RespawnAfterUse` 留副本的做法删除。
- **消耗品（`UseConsumableItem`）**：非最后一席在一个原地生成的不可见替身（`BlankObstacle`）上跑原版使用：原版的 `UseableOff`/`Destroy`/`RoomRequiredObjects[替身]` 落在替身上，真物件不动；第一位领取者先把真物件移出 `RoomRequiredObjects`，原版自己的 `CheckRoomExitsReady` 随即解锁出口。最后一席在真物件上跑，原版移除它。
- **一套份额记录**（lead 决定，`src/gameplay/shares.lua`）：每个房间奖励都是 `load.shares` 里的一条记录：`share=loot|pickup`（loot = 祝福、锤子、石榴；pickup = 消耗品）、`kind=<原版奖励名>`、`seats[席].consumed`、`order`（领取顺序）、`firstClaim`（做世界部分的第一位）、`byId`（物件 id → 记录）。loot 的抽取与回执（`gameplay/boon.lua`、`hack/stock_boon.lua`）与消耗品的领取（`hack/seat_use.lua`）都只读写它；原来的 `load.boonClaims`、`useShares` 删除。每席不同奖励种类（PerfectClear 等）由 p4 在它上面加 `seats[席].kind`。
- 读回：`share share=loot|pickup kind=… id=… object=<物件> taken=<领取顺序> firstClaim=… stands=<物件是否还在>`；`reward list` 的非祝福行带 `taken=… state=available|taken`；再领读回 `already-taken`。
- 资源类消耗品写的是原版钱包 `GameState.Resources`，每席钱包属 perseat 任务。

### 13.4 过场主角与输入阻断（D047-3）

- 主语：原版使用、对话在使用者上下文里跑，演出（`FreezePlayerUnit`、镜头、动画）以发起席为主角；无主语的任务仍取代表席（P3）。
- 其他席冻结：唯一的每席输入阻断 `Game:SeatInputBlock(seat)`（`hack/input_route.lua`，与 dialog 合并后的一个函数，lead 决定，审计 B #5）→ `{ reasons = {talk=…, cutscene=<席:对象>}, first }`。`cutscene`（`Game:CutsceneBlock`，`hack/seat_use.lua`）：某席的使用任务在跑，且原版在这个任务里把使用者停住或定住（P7 起记到该席：`Game:SeatStockBlocks(席).stop/move`，§12.6）时，所有席都被阻断；`talk`：对话（dialog）。`SubmitInput` 只查它（输入置为中性）；snap2 的 `hud[seat].blk` 把它带给访客，访客的本席预测据此暂停（`ownSeat pausedBy=blocked`）。
- 读回：`use tasks=… frozen=<是否阻断> by=<席:对象>`；`seatInputBlock <席:原因+…> neutralInputs=…`。

### 13.5 镜头 frame-all（`src/gameplay/camera.lua`、`src/hack/camera.lua`）

- 每个席位窗口的镜头框住所有在线存活席：本地英雄加其他存活席的英雄木偶。服务器窗口不做镜头（D078：权威不做显示）。原版调用：`LockCamera({ Ids = 各单位, Retarget = true })`（原版守卫开场同样一次框两个单位，EncounterLogic.lua:1949）与 `AdjustZoom`。
- 缩放：从房间的 `ZoomFraction` 起，只在需要时拉远：缩放 f 时视野是 1920/f × 1080/f，每席离中心不超过半视野的 80%；最远 0.5（再远读回 `fits=false`）。一席时等同原版跟随。
- 何时调用：只在状态变化时（D079，不按时间）：席位集合变化、缩放变化 ≥0.03、换房（场景）或原版演出结束（原版在这两处把镜头锁回自己的单位）。原版在导演镜头时不碰：输入阻断、界面、对话、死亡演出、离房（`hold=`）。
- 读回：访客 `view-status.txt` 的 `camera mode=frame|follow ids=… seats=… center=… spread=… fraction=… base=… fits=… applied=… why=… hold=…`；`trio camera` 并排列出两个席位窗口。

### 13.6 测试

离线：`tests/aggro.lua`（原版 Main/EnemyAILogic：固定种子下 80/20 与其余均匀、AI 任务跨 wait 保持目标、离线/倒地席不是候选、非 AI 调用只作用域、StagedAI 在目标死后继续、全员死亡才停、钩子单层）；`tests/seat_use.lua`（原版 InteractLogic/RoomLogic/PresentationBiomeO：世界对象在使用者上下文、演出期间每席阻断并进 snap2、按键取范围内最近、锤子每席一份与副本不占房、船舵走投票后以发起者跑原版、NPC）；`tests/reward_cli.lua MaxHealthDrop`（原版消耗品每席一份、首领解锁、末领移除）；`tests/camera.lua`；`tests/own_seat.lua`（`blk` 只停本席）。

实机：`tools/trio/live-p5.ps1`（见 §13.7）。

### 13.7 实机读回（trio，`tools/trio/live-p5.ps1`）

`.\tools\h2t.ps1 trio run --owner p5use --expect 30m --cmd "& .\tools\trio\live-p5.ps1 -Out <dir>"`（`-Only A,C,P,W,X,O` 只跑某几段）。每项“前态（CLI 造）→ 一个动作 → 带超时轮询的后态读回”，并读回两访客的呈现（木偶数 > 0、`viewGuard errors` 增量 0，`docs/testing.md` 第 9 条）。最终代码上（合入 dialog 第二段、perseat 一二段、P7、multitrio 二段之后，build b5f60a6）run21 全部各段通过（视频 key `p5/all`，`p5use-20261202-120826-921271.mp4`）；此前 run10/run11（a6af0fb/c78eb97，合并 dialog 第二段之前）也全部通过。下表数值取 run21：

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| A1 选目标 | F_Combat01，`god all lock`，`env keep-one`（只剩 Brawler），`strike 2 1` | 敌人自己的 AI 做 50 次决策（轮询 `aggroEnemy decisions`） | `last=2`，席 2 占 34/50 = 0.68（规则 p=0.80，阈值 ≥0.60；N=50 时误判 < 0.1%，N=20 时约 1%：run19 读到 11/20） |
| A2 翻转 | A1 后态，`strike 1 1` | 同上 | `last=1`，席 1 占 35/50 = 0.70 |
| C 镜头 | 席 2 `teleport 2 near seat:1 200` | `teleport 2 near seat:1 2000` | 两访客窗口都 `mode=frame ids=<本地英雄,他席木偶> spread=1000,0 fraction=0.768 base=0.800 fits=true why=zoom`；服务器窗口不做镜头（D078） |
| P1 生命上限每席一份 | `loot MaxHealthDrop` + `enter F_Combat02`、`env clear` | `use 1 <物件>`；再 `use 2 <物件>` | 席 1 后：席 1 MaxHealth 30→55、席 2 仍 30、`share share=pickup … taken=1 firstClaim=1 stands=true`、`door=unlocked`；席 2 后：席 2 55、`taken=1,2 stands=false`；再领 `ERR` |
| P2 锤子每席一份（D078） | `loot WeaponUpgrade` + `enter F_Combat03`、`env clear` | `use 1 <物件>` → `wait menu 1`（选项行）→ `reward choose 1`；`use 2 <物件>` → … | `share share=loot kind=WeaponUpgrade`：席 1 得自己的锤子特质（run11 StaffExHealTrait），服务器不开选择界面，`door=unlocked`；席 2 自己抽、自己选；`taken=1,2 stands=false` |
| W1 床 | `reset new I_PostBoss01` | `use 2 DreamBed01` | `UseRecord.DreamBed01` 0→1；`use frozen=true by=2:DreamBed01`；两访客 `ownSeat pausedBy=blocked:cutscene` |
| W2 镜 | 同上 | `use 1 NightMirror01` | `UseRecord.NightMirror01` 0→1；`frozen=true by=1:NightMirror01`；两访客 `pausedBy=blocked:cutscene` |
| X1 NPC | `reset new I_PostBoss01`（`HecateBossFirstAppearance` 记录已设），两席 `teleport` 到 NPC 旁（D066 集合） | `use 1 NPC_Zagreus_Past_01` | dialog 第二段的行 `talkCurrent seat=1 name=ZagreusPastFirstMeeting shared=true mainline=true`；任务 `useTask seat=1 kind=npc` |
| X2 笼 | `reset new H_Combat01`（门建房，笼奖励） | `use 2 <FieldsRewardCage>` | 原版 `StartFieldsEncounter` 以席 2 运行，新敌人出现 |
| X3 船舵投票（D061-1） | `reset new O_Combat01`，`env kill-all` 到原版提供船舵（指纹 `wheel=<id>`：`MapState.ShipWheels[id].ReadyToUse`，run21 为 `ShipsSteeringWheelLeft`，kind=vote） | `use 1 <船舵>`，`exit 2 confirm` | `exitLast door=<船舵> initiator=1 result=go reason=all_confirmed`；`useTask seat=1 kind=vote`（原版船舵以席 1 运行），新一段敌人出现 |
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
| run18 | P5 各段通过 | 合入 perseat/P7 后；perseat 掉落行前态失败：首领开场句等“继续”挡住 BossIntro，原版单位那一席的采样器等 `IsInputAllowed` 不绑定，席 2 单位不生成（第 3 类，315d65f 解耦） |
| run19 | A2、X3 失败 | 合入 dialog 第二段后。A2 11/20（N=20 统计误判，改 N=50）；X3 进房瞬间中央船舵默认可用、`ShipsEncounterSetup` 尚未关掉，被当成投票目标（第 3 类，改为只认 `MapState.ShipWheels[id].ReadyToUse`，6762885）；perseat 开场句检查过早 |
| run20 | 未开始 | 另一套 trio 的 Hades 被当成外来进程；合入 multitrio 后录像改标题失败（基础设施，multitrio 已修） |
| run21 | 全部通过 | b5f60a6；perseat 掉落行：击杀后首领结局对话等“继续”，遭遇完成在它之后（前态脚本在等待时推进，a56d790） |
| run22 | perseat take、drop 通过 | a56d790：take 席 1 MixerFBoss 3→4、席 2 仍 7（两访客 HUD 一致）；drop 击杀后两席各领一份，两钱包 0→1（视频 key `perseat/drop`） |

尚未覆盖或已知局限：

- 镜（`TimeMirrorPresentation`）与床打开的是原版界面/长演出，使用任务一直 `running=true`，期间全员冻结；服务器不坐人，界面由谁、在哪个窗口关属访客界面任务（与 D061-2 结算画面同类，根源第 2 类：原版界面只有一个玩家）。
- 釜、矛、`EndRunBoon`、Hub 门在 Hub 里，`reset new` 不能进 Hub（G4 hub 任务）；它们走同一 `RunStockUse`（object）或投票（`UseEscapeDoor`、`DeathAreaSwitchRoom`），只有离线覆盖。
- 船舵段之间若有奖励（O 区多段房），`env clear` 停在段奖励出现处（这正是“清场”的读回条件），之后要先领奖才会有下一段船舵。
- 锤子/石榴的选择界面（以及祝福的）在各席窗口呈现，属 guestui；现在用 `reward choose`。商店等房间奖励以外的 loot 的 use 被拒（D078）。
- 资源类消耗品写原版钱包 `GameState.Resources`，每席钱包属 perseat。

## 14. 倒地、一夜结束、复活与掉线（D026、D061-3、D080、D084；`down` 任务）

模块：`src/hack/down.lua`（规则），`src/hack/seat_down.lua`（Game 方法：注册表钩子 `Kill`/`KillHero`/`Damage`/`Heal`，`SeatIsDown`、`DownSeats`、`DownLine`）。一套规则，不问哪一席持有原版单位（D049、D050）；受害者是哪一席按席表查（`SeatOfHero`），不比较 `CurrentRun.Hero`。

### 14.1 规则

| 情形 | 条件 | 结果 |
| --- | --- | --- |
| 倒地 | 原版 `Damage` 致死调 `Kill`（`Killed`，不是 `IgnoreLastStand`/`CauseOfDeathOverride`），受害者是任一席英雄，在一夜的房间里（不是 Hub、不在死亡处理中，run 不是 `Cleared`/真结局/梦境），且另有一席**未倒地** | 该席倒下：英雄表保留（祝福、最大生命、武器），`Health = 0`，单位留在房间里呈惰性（§14.2）；不调原版 `Kill`/`KillHero`（lead A-Q7：不移除重建） |
| 未倒地（D084） | 名册里没有倒地记录的席，**在线与否都算**：掉线而未倒地的席让本夜保持（单位惰性、等待重连）；单位还没绑定的在线席（刚进房、刚重连）也算 | — |
| 一夜结束 | 只由致死触发：一次致死后没有任何未倒地的席（D084：掉线从不结束一夜，每步不做结束判定） | 在**最后倒下那一席**的上下文里放行原版 `Kill`（绕过倒地钩子），原版把它当“那个英雄”：`KillHero`、死亡演出、`KilledByName`/`CauseOfDeath`/`EndingHealth`、回营 `LoadMap`，读 `CurrentRun.Hero` 的判定都在该席上下文求值（D061-3）。它作为一个原版任务运行，任务在该席的作用域内发起，所以任务自己的上下文就是该席，跨死亡演出的 `wait` 保持；不在同步作用域里跨等待（实机 run3：作用域跨回营载图，关闭时写回已被 Hub 换掉的表，`foreignWrite=2`）。每夜一次（`downs.ending`），之后任何席的致死都被扣住 |
| 强制死亡与原版脚本 | `IgnoreLastStand`、`CauseOfDeathOverride`，或 run 已 `Cleared`/真结局/梦境；原版脚本直接调 `KillHero`（剧情、片尾） | 照原版：`Kill` 在受害者自己的上下文里放行；任何原版 `KillHero` 都结束本夜并清掉全部倒地记录 |
| 复活（D026） | 原版单位在新房间做 `SetupHeroObject`，上一房间 `Leaving`（经出口或 `LeaveRoom` 换房） | 每个倒地席 `Health = 1`，最大生命与祝福不变，记录清除。同一房间重载（检查点）保持倒地 |
| 掉线 ≠ 倒地 | 该席在线状态 offline | 单位原地惰性（不受伤、不被选中、不阻挡、不接收输入），不倒地、不复活；换房后它在新房间的单位同样惰性；重连后原地恢复。掉线而未倒地的席算未倒地：其他席都倒下时本夜保持，等它回来（D084）。代表席、选目标仍只取在线席（D080） |

### 14.2 惰性单位

倒地或离线的席，单位用原版的每英雄标志助手在**该席上下文**里设置，所以作用于该席自己的英雄表与单位：`SetPlayerInvulnerable`（`InvulnerableFlags` + 引擎 `SetInvulnerable`）、`UntargetableFlags`（原版 `GetTargetId` 跳过此英雄）+ 引擎 `SetUntargetable`、`SetPlayerPhasing`（`CollideWithUnits` 关）、`Stop`。标志名统一为 `H2TInert`。原版 `SetupHeroObject`（原版单位）与 P2 的每房初始化（访客席）每房清空这些标志表，所以每步对照“应惰性”与“标志在、单位 id 未变”重新施加或撤销（D079：轮询状态，不按时间）。`Damage` 钩子对惰性席的非强制伤害直接返回，`Heal` 对倒地席返回（保持 0）。

访客窗口按快照呈现：倒地席的英雄 `al=false`（`hack/actors.lua`）。原版英雄没有死亡动作（`HeroData` 无 `DeathAnimation`，原版的死亡是整屏演出），所以推导把不存活的英雄木偶**隐藏**（`client/present.lua` `rec.hidden`，`cause=down`；`client/view.lua` 设木偶透明度 0），状态恢复存活即显示（A-Q7 的“倒地/隐藏”取隐藏）。名牌保留在原位。掉线席照常显示、不动。

### 14.3 职责转移（问题图 hostdown=transfer）

现在没有首席；原版单位那一席（`StockSeat`）只是绑定事实（§10.1）。它倒下或掉线时：

| 职责 | 由谁承担 |
| --- | --- |
| C 类“那个英雄”（无主语的原版任务、静止值） | 代表席：编号最小的在线且 `Health > 0` 的席（§2），倒地与离线席自动跳过 |
| 敌人选目标 | 在线、存活、未倒地的席（`hack/aggro.lua`） |
| 输入、领奖、use | 倒地席都拒绝：原版单位那一席的采样器 `HeroStands` 为假（`stock unit unavailable`），访客席 `seat down`；`SeatUse`、`reward take` 拒绝 |
| 出门投票、进房屏障 | 只等在线席（P3）；倒地的在线席仍可投票 |
| 镜头 | frame-all 只框存活席（§13.5） |
| 换房时访客出生点、原版每房初始化 | 仍以原版单位为锚（绑定层），倒地不影响 |

**原生层限制**（根源第 2 类：原版机制不支持）：引擎只有一个原版玩家单位 `_PlayerUnit`。它那一席倒地时，引擎里只认“玩家单位”而不经 Lua `CurrentRun.Hero` 的路径（没有 `LockCamera` 时的默认镜头、原生的触碰拾取、`NotifyOnPlayerInput` 一类等待、`GetTargetId` 之前的引擎默认目标）仍指向这个倒地的单位；它已无敌、不可选中、不阻挡，所以不会被打、不会挡路，但这些原生路径不会转给代表席。完整转移要换引擎的活动单位（`SwitchActiveUnit`）或重建原生层，不在本任务内。

**回营**：死亡演出与 `KillHero` 的记录以最后倒下的席为主角（上表）。`LoadMap` 回营后，权威的 Hub 仍由 C 类守卫把原版单位绑到原版英雄表（`SetupHeroObject`），Hub 是客户端本地模式（D068），各窗口播哪段回营对白、以谁为主角属 hub 任务。非主角的倒地席带着 `Health = 0` 进 Hub（原版只重置主角的生命），下一夜 `StartNewRun` 为每席新建英雄表。

### 14.4 删除

| 删除 | 依据 |
| --- | --- |
| `hack/guest_transition.lua`（`capture`/`arrive`）、访客绑定状态里的 `health` 记录、`EnsureGuestActor` 按记录写回生命 | 生命随该席的 run 英雄表（P2 §9.1）；复活对所有席由 `down.lua` 做（D050） |
| `Down.kill` 的“访客在自己上下文致死 → 在原版单位上下文里原版 `Kill`、单位按敌人销毁”分支，以及“只有原版单位的英雄才会被扣住”的判断 | 一套规则（D049、D050）；A-Q7 |
| `game.seatDowns` | `game.downs`（所有席）；`Game.STATE_SCHEMA` 3 |
| `tools/seatctx/p2-down.ps1` | `tools/trio/live-down.ps1` |

### 14.5 读回

- `status.txt` 与 `seatctx integrity`：`down seats=<席:standing|unbound|down|down+offline|offline|dead,…> inert=<席:down|offline,…> downs=<n> revived=<n> lastRevived=<席> ended=<席>:<all-down|forced|retail>|none killHero=<n> killHeroAs=<原版 KillHero 运行时 CurrentRun.Hero 所属的席>`。
- `seatctx integrity` 的 run 行 `down=<倒地席>|none`；`bodies` 行倒地席带 ` down`。

### 14.6 离线验收

`tests/stock_seat_down.lua`（已安装原版 `CombatLogic` 的 `Damage`、`SetPlayerInvulnerable`/`SetPlayerPhasing`、`RoomLogic` 的出门；原版 `Kill` 端口按 `victim == CurrentRun.Hero` 分支，`KillHero` 端口断言它的英雄就是 `CurrentRun.Hero`）：

1. 原版单位那一席倒下（先触发一次死亡抵抗）：Health 0、表保留、单位惰性、另一席不受影响、代表席离开席 1、输入拒绝、治疗被挡；同房重载仍倒地；经出口换房 1 HP、最大生命与祝福保留、标志撤销；重复 setup 不再复活（两种加载顺序）。
2. 访客席同样倒下：单位不销毁、快照 `alive=false`、输入拒绝；换房 1 HP。
3. 全员倒地，最后倒下的是席 2 或席 1：原版 `KillHero` 只跑一次，以最后倒下那一席为 `CurrentRun.Hero`；记录清空；静止值复原。
4. 席 1 倒下后席 2 掉线：本夜保持（席 2 惰性、不倒地）；席 2 重连后本夜继续；席 2 再致死结束本夜、主角席 2（D084）。
5. 席 2 掉线：惰性、不倒地、不受伤、不被敌人选中；换房后仍惰性、不复活；重连后恢复；席 2 再掉线时席 1 致死只倒下、本夜保持（D084）。
6. 强制伤害（席 2 为主角）、剧情 `KillHero`、单人致死照原版。

`tests/seat_hero.lua` 第 7、8 段：生命随表跨房；席 2 在自己上下文致死且席 1 存活 → 席 2 倒下、原版 `Kill` 不运行、席 1 不变。

`tests/seat_context.lua` 第 5a 段（原版调度器）：在某席作用域内发起的一夜结束任务跨等待以该席运行，该席离开后按代表席继续，`foreignWrite` 不变。

`tests/present.lua`：不存活的英雄木偶隐藏（`cause=down`），恢复存活后显示。

### 14.7 实机读回（trio，`tools/trio/live-down.ps1`）

`.\tools\h2t.ps1 trio run --owner down --expect 25m --wait 1800 --cmd "& .\tools\trio\live-down.ps1 -Out <dir> -Publish"`。致死只用 CLI（`trio hp <席> 1` + `trio hurt <席> 5`，房间已 `env clear`）；进有敌人的房间时 `god all on`（规则 1）。最终 run6（f50064b，合入 h2t-development 后，83 项全过，视频 key `down/stock`、`down/revive`、`down/offline`、`down/offline-hold`、`down/wipe`）：

| 阶段 | 前态 | 动作 | 后态读回（权威 + 两访客） |
| --- | --- | --- | --- |
| stock | F_Combat01 清场，god 关，席 1（原版单位）1 HP | `hurt 1 5` | `down seats=1:down,2:standing inert=1:down killHero=0`；席 1 `hp=0/30 dead=false` 祝福不变；房间不变、`handlingDeath=false`；代表席 2；席 1 输入 `stock unit unavailable`；访客 2 的席 1 木偶 `cause=down`（隐藏）；席 2 `input` 移动 dx=180 |
| revive | 席 1 倒地 | `enter F_Combat02`（原版 `LeaveRoom`） | 席 1 `hp=1/30`、祝福保留，`revived=1 lastRevived=1`，代表席回 1 |
| revive（访客席） | F_Combat02 清场，席 2 1 HP | `hurt 2 5` | 席 2 倒地，单位 id 不变（不销毁，A-Q7），`inert=2:down`，代表席 1，访客 1 的席 2 木偶 `cause=down`；`enter F_Combat03` 后席 2 `hp=1/30`、输入 `ready` |
| offline | F_Combat02，席 1 领奖出口已开，两席满血 | `net 2 leave` | `seats=1:standing,2:offline inert=2:offline`，不倒地；单位原地、HP 不变；`hurt 2 5` 不掉血；席 1 单独 `exit 1 start` → `result=go`；F_Combat03 里席 2 的单位仍惰性、HP 不变、`revived` 不增；`net 2 rejoin` 后 `inert=none`、`2:standing`、输入 `ready` |
| offline-hold（D084） | F_Combat02 清场，席 1 倒地（CLI），席 2 满血 | `crash 2 freeze`（心跳超时 → offline） | `seats=1:down,2:offline inert=1:down,2:offline killHero=0`、`handlingDeath=false hub=none`：本夜保持；`crash 2 resume` 后 `2:standing`、席 2 不再惰性、输入 `ready`、移动 dx>0，席 1 仍倒地、`killHero` 不变 |
| wipe | F_Combat02 清场，席 1 倒地，席 2 1 HP | `hurt 2 5` | `ended=2:all-down killHero=1 killHeroAs=2`（原版 `KillHero` 只跑一次，以最后倒下的席 2 为 `CurrentRun.Hero`；视频里死亡演出在席 2 的单位上）；权威回 `Hub_Main`；两访客仍 `joined`、`viewGuard` 增量 0 |

每阶段两访客：木偶数 > 0、`viewGuard errors` 增量 0、本席误差在阈值内。结束：`leak=0 foreignWrite=0 caught=0 error=0 openAtRefresh=0 detectMismatch=0`；两访客隔离计数 0；真实存档目录 `isolation.py compare` exit 0。

边界（hub 任务）：一夜结束后访客停在战斗房（木偶模式不跟随 Hub 图，`PatchLogic.lua:738`，hub 任务改为本地模式），权威 Hub 里说回营台词的是原版单位那一席。trio run 结束时健康检查因此重启实例（`guest1 not at seat 1`）。

过程中的失败（视频已发布）：run1 木偶播受击动作（英雄无死亡动作 → 改为隐藏）、全灭后访客不进 Hub（边界）、之后 `reset safe` 超时；run2 脚本换房时 god 关、两席 1 HP 被敌人打死（违反规则 1，改为 god on 过房），一次 OBS 207 未就绪（重试）；run3 `foreignWrite=2`（见 §14.1 一夜结束）与脚本把累计计数当 0；run4 按 D080 全过（68 项），D084 后 run5 的 offline-hold 全过、wipe 前置因脚本竞态（同图 `enter` 后席 2 单位未绑定就写 HP）失败，脚本改为轮询绑定。

## 15. 世界事件作用于全员（bossmp，D081；combat-risk M3/M4/M5/M6）

模块 `src/hack/seat_world.lua`（Game 的一部分，只在权威端，注册表主人 `seatWorld`，优先级 65：在 `aggro` 之内、`seatBlock` 之外），世界任务的识别与跟随在 `src/hack/seat_context.lua`。原则（D081）：作用于“那个英雄”的世界事件作用于全员；判定“英雄是否在某处”的世界机制按任一在线存活席。不按守卫写特例。

### 15.1 根源（三类）

- **需求矛盾**（已由 D081 决定）：提丰假死的变形与占点、雾发射器的“可被打”、世界演出期间其他席、克洛诺斯换阶段的落点——原版只有一个英雄，多人下答案要用户定：全员变形、任一席推进；任一席在雾内即可被所有席打；全员冻结/无敌/清效果；全员传送、按落点周围分散。
- **原版机制不支持**：引擎的距离通知只认给定的单位；时间倍率按引擎组 `HeroTeam` 设，原生访客单位是否在组里由引擎决定（§15.4 实测）；访客本地英雄由访客自己的引擎推进，不知道权威的倍率。
- **实现缺口**（第 3 类）：P7 的全员入口只管输入封锁，入口内的无敌/免推/清效果/传送/换弹仍只给上下文英雄；P5 的 `aiFollowLive` 只对选过目标的敌人 AI 任务，代表席开始的房间/遭遇线程在该席倒下后按“英雄已死”停摆（R9）。

### 15.2 世界任务与代表席跟随（M6，`seat_context.lua`）

- **世界任务**：没有席位主语的任务——从顶层开始且触发器没有指名席位（房间/遭遇线程、无主语的引擎触发），或在世界任务里、在任何主语作用域之外 `thread` 出来的任务。触发器指名的席、`Ctx.scoped` 的主语作用域（伤害作用域、席位使用、各席授予）里开始的任务不是世界任务；敌人 AI 任务第一次 `Ctx.retask`（P5 选目标）起有了主语。`Ctx.inWorld(s)`：主线程上没有打开的主语作用域；任务里该任务是世界任务且本协程没有打开的主语作用域（作用域可以跨 `wait` 打开，所以按协程计数）。
- C 类守卫（代表席、原版单位、HUD、计时器的世界部分）与 `IsAIActive` 的“已死目标以代表席询问”是**世界作用域**（`Ctx.worldScoped`）：它们只是给“无主语”选一个英雄，里面开始的任务仍是世界任务。
- **跟随**：任务继续时，若它是世界任务（或选过目标的 AI 任务）且记下的英雄已倒下（`IsDead`、`Health <= 0`）或该席离线，而代表席存活在线，就以代表席继续（计 `repFollowLive`；AI 任务仍计 `aiFollowLive`）。全员倒下时不跟随，原版的“英雄已死即停”照常生效。

### 15.3 全员入口内的英雄原语扇出（M5）

在 C 类全员入口（`Part.ALL_ENTRIES`，§12.3；及入口内 `thread` 出来的任务）里，目标是上下文英雄的原语先照原版执行一次，再对其他每个在线存活席**在该席上下文里**各执行一次：

| 原语 | 其他席得到 |
| --- | --- |
| `SetPlayerInvulnerable`/`SetPlayerVulnerable`、`AddPlayerImmuneToForce`/`RemovePlayerImmuneToForce`（CombatLogic.lua:1999-2054） | 同一个 flag（D081-3 全员无敌、免推，结束时全员恢复） |
| `ClearEffect({ Id|Ids 含上下文英雄 })` | 同样的清除，`Id` 换成该席单位（全员清效果） |
| `ApplyEffect({ DestinationId = 上下文英雄 })` | 同一效果施加到该席单位（D081-1 提丰假死全员变形） |
| `ReloadAmmo(weaponData)` | 持有该武器的席各换一次弹（克洛诺斯换阶段的投石） |
| `Teleport({ Id = 上下文英雄 })` | 同一落点，按席偏移：第 k 个其他席在半径 150 的环上（0°、90°、180°…）（D081-4） |
| `MoveHeroToRoomPosition(args)` | 每席一个走位任务（`MoverId` = 该席单位，在该席上下文），停在离落点再远 150·k 处；包括原版那一份在内，每个走位任务是“该席自己的副本”，它内部的通知与 flag 只属于该席 |

扇出出来的副本不再扇出、也不再放宽距离通知。读回 `status.txt` 的 `seatWorld last=… fan:<原语>=… fanError=…`。

### 15.4 距离通知按任一席/全员（M3）

在世界任务或全员入口里，`NotifyWithinDistance`/`…Any`/`NotifyOutsideDistance`/`…All` 的参数里有上下文英雄（`Id`/`Ids` 或 `DestinationId`/`DestinationIds`）时，换成所有在线存活席的单位：接近改调原版 `NotifyWithinDistanceAny`（任一席进入即通知），离开改调 `NotifyOutsideDistanceAll`（全员离开才通知）；`Notify`、`Distance`、`ScaleY`、`Timeout` 原样。另一边是单个 id 时，席位放在 `DestinationIds`（原版用过的列表形状，RoomLogic.lua:4628、EnemyAILogic.lua:6050），距离对称。有主语的任务（选过目标的 AI、触发器指名的席）不改。覆盖：雾发射器 `FogAI`（R4，D081-2）、提丰/异常占点 `Track…CapturePointChallengeProgressReal`（D081-1，挑战线程从假死转换这个全员入口里开始）、`WaitForWithinDistance`、房间 `DistanceTrigger`、靠近刷怪（R11）。读回 `notifyAny=`、`notifyAll=`。

### 15.5 时间倍率是状态（M4）

- 状态：原版 `GetPlayerGameplayElapsedTimeMultiplier()`（`SessionState.PlayerGameplaySlows` 的最小值，克洛诺斯时停 0.3）与 `MapState.SimSpeedChanges` 的最低比例（普罗米修斯先见 0.05 等）。二者之积小于 1 时进 snap2 `room.tm`。
- 权威：每步把玩家倍率给其他每席的单位（`SetThingProperty ElapsedTimeMultiplier`，与原版给 `HeroTeam` 的值相同，变化时才写）：世界规则作用于每席，与原生访客单位在不在 `HeroTeam` 组无关。模拟速度是整个引擎的，权威上本来就作用于所有单位。读回 `seatTimeScale player=… sim=… tm=… applied=seat<n>:<值>`。
- 访客：本席把本地英雄的 `ElapsedTimeMultiplier` 设为 `room.tm`（没有时 1），于是本地预测与权威同速，不靠纠正。读回 `view-status.txt` 的 `ownTimeScale value=… applied=…`。
- 原生层实测见 §15.7 L5（`bossmp heroteam`：只改引擎 `HeroTeam` 组的倍率，不经 Lua 状态）。

### 15.6 离线验收

`tests/bossmp_stock.lua`（已安装原版脚本、原版调度器；引擎替身记录无敌、免推、效果、传送、走位、距离通知与时间倍率的调用）：

| 测试 | 结果 |
| --- | --- |
| 钩子 | 13 个原语/通知各一层，链为 `seatWorld`；热更 3 次后仍一层 |
| 全员入口外不扇出 | 席 2 自己的无敌只给席 2 |
| O1 原版 `GenericBossKillPresentation`（击杀者席 2） | 两席都 `InvulnerableFlags.GenericBossKillPresentation`，两席效果都清，演出结束两席都恢复 |
| 原版 `ChronosPhaseTransition` 1→2（AI 瞄准席 2） | 两席无敌、输入封锁；席 2 传送到 645921，席 1 在落点旁 (150, 0)；两席 `Inked` 都清、投石都换弹；结束后都恢复 |
| D081-1 全员入口内 `ApplyEffect` 到英雄 | 两席都施加；入口外只有目标 |
| `MoveHeroToRoomPosition` 在全员入口内 | 每席一个走位，席 1 停得更远；各自的到达通知不放宽 |
| R4 原版 `FogAI`（世界任务） | 进雾 `NotifyWithinDistanceAny` 两席，出雾 `NotifyOutsideDistanceAll` 两席 |
| 选过目标的 AI 任务 | 通知不变 |
| R11 原版 `WaitForWithinDistance` | 两席在 `DestinationIds` |
| D081-1 占点（假死全员入口里开始的挑战线程） | 等待与推进都按两席；超时一次进度 +1 |
| O2 原版 `PolyphemusBoulderManager` | 席 1 倒下后下一块落石以席 2 为准，`repFollowLive` +1；全员倒下不再跟随 |
| 世界任务识别 | 主语作用域里与其中开始的任务不是世界任务 |
| M4 原版 `ChronosTimeSlow` | `HeroTeam` 0.3；`room.tm = 0.3`；席 2 单位得到 0.3（只写一次）；结束后 `room.tm` 消失、席 2 回到 1 |
| 测试包 | `aggro force` 固定选目标（`why=forced`），`effect` 用原版数据施加，`bossmp status` 两席行 |

另：`tests/own_seat.lua`（本地英雄按 `room.tm` 设倍率、回到 1、读回），`tests/world_view.lua`（`room.tm` 只接受 [0, 1)），`tests/boss.lua`（非守卫按名/id 选择、`boss weapon` 写 `ForcedNextWeapon`、未知武器拒绝）。

### 15.7 实机读回（trio，`tools/trio/live-bossmp.ps1`）

`.\tools\h2t.ps1 trio run --owner bossmp --expect 45m --wait 1800 --cmd "& .\tools\trio\live-bossmp.ps1 -Out <dir> [-Only L1,L5] -Publish"`。每项一段视频（task `bossmp`，key `bossmp/<项>`），前态全用 CLI（守卫检查点 `bossI/bossN/bossF/bossQ`、`boss phase`、`teleport`、`aggro force`、`boss weapon`、`effect`），一个动作，读回权威与两个访客（规则 9）。结果见下表（随各轮更新）。

| 项 | 前态（CLI） | 动作 | 后态读回（第 6 轮，合并 h2t-development 后，全部通过；视频 task `bossmp`，key `bossmp/L1`…`L5`） |
| --- | --- | --- | --- |
| L1 克洛诺斯 1→2 | `reset bossI`，`boss phase 2..4`，席 1 在守卫左 350、席 2 在右 350，`aggro force Chronos 2`（读回 `lastPick=2 why=forced`） | `boss phase 5 --seat 1`（原版 `Damage` 越过第一相 0 线） | 转换中两席都 `inv=ChronosPhaseTransition`、都 `blk=stock:ChronosPhaseTransition`；换阶段台词由 CLI 推进后两席都释放；两席都到新场地（席 2 (4418,4038)→(19247,6358)，席 1 在落点旁，相距 150）；第 5 段、第 2 相、16000 血；两访客镜头都框两席（`fits=true`） |
| L2 波吕斐摩斯抓席 2 | `reset bossN`，席 2 在守卫旁 200、席 1 在 900，`aggro force Polyphemus 2` | `boss weapon PolyphemusPlayerGrab`（他自己的 AI 出招） | 只有席 2 `blk=stock:PolyphemusPlayerGrab+PreGrab`，席 1 `blk=none`；访客 2 `seatHud blk=…` `pausedBy=blocked`，访客 1 `blk=none`；抓取中席 1 探针 dx=279；放开后席 2 被抛出（(5595,9249)→(5953,9139)）并能移动 |
| L3 赫卡忒变形席 2 | `reset bossF`，两席分开 | `effect 2 HecatePolymorphStun --from Hecate` | 席 2 `HostilePolymorph=true`、原武器 `BlockWeaponFailedToFire`；席 1 `HostilePolymorph=nil`；变形中席 2 仍可移动（dx=24，变形减速），席 1 dx=231；12 s 后结束。访客单位的武器表没有变形武器（`WeaponMorphed*` 不在 `weapons=`）：原生访客单位装任意武器属 M2/nativeinput 缺口 |
| L4 雾发射器 | `reset new F_MiniBoss02 --preset P2`，`env keep-one`，两席都在雾外（`invulnerable=Generic`） | `teleport 2 near FogEmitter_Elite 150`（席 2 独自进雾） | `invulnerable=none`（`notifyAny`）；`boss hp <hp-50> --seat 2` 落到护甲 1450→1050；席 2 再出雾：`invulnerable=Generic`（`notifyAll`） |
| L5 克洛诺斯减速 | `reset bossI`，推进到第 5 段（`ChronosUltimate` 已装备） | `boss weapon ChronosUltimate`（他自己的 AI 出招） | `seatTimeScale player=0.3 tm=0.3 applied=seat2:0.3`；两访客 `ownTimeScale value=0.3`；同样 1.5 s 输入两席位移比 0.41 / 0.31；两访客本席误差 p95 2.7（阈值 96）；结束后全部回到 1 |

原生层（L5 的 `bossmp heroteam 0.3`，只改引擎 `HeroTeam` 组的倍率）：原版单位那一席比例 0.30–0.43，访客席 0.67–0.96（第 3、6 轮）——原生访客单位基本不受 `HeroTeam` 组倍率影响，所以 §15.5 的“权威给其他席单位设倍率”是必须的，不是冗余。

每项读回两访客木偶 >0、`viewGuard errors` 增量 0、本席误差在阈值内；不变量 `leak/foreignWrite/openAtRefresh/detectMismatch/caught/error` 全 0；真实存档目录一致。

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| 1 | L1 转换中通过、转换后失败；L2 失败；L3 通过；L4 脚本错 | L1：换阶段台词等发起者 Continue，脚本改为 CLI 推进；L2：**原版 `BossIntro`（全员入口）里启动的守卫 AI 继承了全员入口**，整场战斗的封锁都给全员——`thread(SetAI)` 不再继承（b902da0）；L4：PowerShell `$out` 即 `$Out` |
| 2 | L1、L3 通过；L2 仍失败；L4 命中读回 0；L5 席 1 探针 0 | 加入口名与调用栈读回 |
| 3 | L5 通过（1.5 s 探针）；L2 读回 `seatBlockHold all input:PolyphemusPlayerPreGrab`、`fan:ApplyEffect@seat1` | — |
| 4 | L4 通过（伤害先落到精英护甲 `HealthBuffer`，boss 探针改为计入护甲）；L2 `@all(BossIntro)` | 读回继承入口的线程函数 |
| 5 | L2 `wrapped=EnemyAILogic:5601`：有阶段的守卫由原版 `SetupAI` 以 `thread(StagedAI, enemy)` 启动 | `Part.AI_TASKS = { SetAI, StagedAI }`，`SetupAI` 摘要进 `RETAIL_BASIS`（3bff935） |
| 6（合并 h2t-development 后） | **L1–L5 全部通过**；脚本收尾写 readbacks 时 PowerShell 5.1 报错（检查不受影响），视频由 `tools/trio/publish-bossmp.ps1` 从 `live.md` 发布 | — |
| 7–15（L6） | 逐步打通前态 | 7：誓约前态生效（`phases=2`），但进了 `Q_Boss01`；8：原版脚本错 `PresentationBiomeQ.lua:1940`（克洛诺斯 793226 不在场：誓约下原版只走 `Q_Boss02`，`Q_Boss01` 带 `NamedRequirementsFalse BossDifficultyActive`）；9–10：誓约第 2/4 段转换期间头长时间无敌，推进改为等可击中并重试；11、13：第 4 段 0 线每次越线只掉约 5000 血、带攻击者时几乎不掉，改为无攻击者并重试到阶段推进；12：检查点恢复后席 2 单位稍后才绑定，探针改为等两席；14：占点是生成的障碍物，`teleport near <id>` 找不到，改为按 `bossmp where` 的坐标；15：除“全员离开后进度回落”外全过——那是脚本按异常占点的写法预期，原版假死占点 `TrackChronosPolymorphChallengeProgressReal` 在圈外只等待不扣进度 |
| 16（L6） | **L6 全部通过**（exit 0，视频 key `bossmp/L6`） | — |

**L6 提丰假死**（第 16 轮）：

| 前态（CLI） | 动作 | 后态读回 |
| --- | --- | --- |
| `reset new Q_PreBoss01 --preset P2 --set GameState.ShrineUpgrades.BossDifficultyShrineUpgrade=4` → `enter Q_Boss02`（检查点 `bossQ2vow`）；原版 `BossDifficultyActive`（`IsBossDifficultyShrineUpgradeActive`，ShrineLogic.lua:939）使头 `Phases=2`（读回 `phases=2`）；`boss phase 2..4`（无攻击者，等可击中）；两席分开，`aggro force TyphonHead 2` | `boss phase 5`（原版 `Damage` 越过第 4 段 0 线：有 `Phases` 时原版置无敌并进入第 5 段 `TyphonFakeDeathTransition`） | 两席都 `HostilePolymorph=true`（`ApplyEffect` 扇出，D081-1）；两席都走到 50059（席 1 距 150、席 2 距 0：每席一个 `MoveHeroToRoomPosition`，**原生访客单位的引擎 `Move` 生效**）；占点开始；席 1 远离（2140）、席 2 独自在圈内：进度 10→16（`NotifyOutsideDistanceAll` 的 `Timeout` 节拍）；全员离开：进度保持 16（原版假死占点圈外不扣）；两访客木偶 >0、`viewGuard` 增量 0 |

原生层（同一轮，`bossmp notify`）：`NotifyOutsideDistanceAll({ Id = 席 1, DestinationIds = 两席, Distance = 5000, Timeout = 0.5 })` 在全员都在范围内时 0.52 s 以超时触发（`timeout=true`）——占点的计时节拍依赖它；`NotifyWithinDistanceAny`（`DestinationIds` = 两席）接触即触发（0.02 s，`timeout=false`）。

提丰的普通版本（无誓约，`Q_Boss01`）没有假死：第 4 段 0 线就是击杀，D081-1 只作用于誓约版。

**D6 诊断（lead：带攻击者时誓约提丰头几乎不掉血）**：测试包 `bossmp damage <单位> <席|none> <量>` 在攻击者的席位上下文里算原版 `CalculateDamageMultipliers`、做一次原版 `Damage`，并读回原版的每个伤害关口（第 17、18 轮，视频 key `bossmp/D6`）。结论：**不是我们的问题**。第 1 段席 1（原版单位那一席 = 原版单人的英雄）、席 2（访客）、无攻击者倍率都是 1，1000 都全额落下；头的 `BaseVulnerability NonPlayerMultiplier = 10` 只对非玩家攻击者（同阵营的克洛诺斯）生效，席位伤害作用域让攻击的席就是 `CurrentRun.Hero`，与单人一致。第 2–4 段打不动的那几下都是**命中护盾**：誓约战里克洛诺斯的战旗 `BattleStandardAoE` 命中时 `AddEnemyHitShield`（ProjectileData_Traps.lua:370），头带 `HitShields=1` 时下一次攻击整次被吃掉（`ProcessHealthBuffer`，CombatLogic.lua:1647），与攻击者是谁无关、原版单人相同。“无攻击者每次越线约掉 5000”也不是单次上限：我们的越线被护盾吃掉，那段时间掉的血来自克洛诺斯自己的攻击（×10）。boss 探针随之改为把被护盾吃掉的一击计为 `shields` 并继续出手（原版等价：一击去一层护盾），不再读成 `blocked`。回归：`tests/bossmp_stock.lua`（经席位伤害作用域，原版倍率对席 1、席 2 都是 1、对克洛诺斯是 10）、`tests/boss.lua`（护盾吃掉两击后命中）。

## 16. 删除旧补丁与冷却按席隔离（D047 P6）

### 16.1 冷却按席隔离（`CheckCooldown` 族）

原版 `UtilityLogic.lua` 的 5 个冷却与计数窗函数（`CheckCooldown`、`CheckCooldownNoTrigger`、`TriggerCooldown`、`ResetCooldown`、`CheckCountInWindow`）读写世界表 `SessionState.GlobalCooldowns` 与 `SessionState.GlobalCounts`。若整表随席交换，敌人 AI 冷却（如 `NewOilSpawned`、`PrometheusForesight`）会在切换目标席时被拆分。

实现（`src/hack/seat_context.lua` `Ctx.cooldownKey`、`src/hack/aggro.lua` `SetAI` 标记）：
- 在 `Ctx.hooks` 中钩住上述 5 个原版函数；当席位上下文开启、任务有英雄席位主语（非世界任务、非 C/D 类世界作用域、非敌人 AI 任务及派生子线程）时，将冷却键加前缀 `"H2T/seat/<seat>/" .. tostring(name)`（计数 `cooldownSeat`），使每席祝福与动作冷却互不阻塞；世界与敌人 AI 冷却保持共享键。
- `tools/research/seat_fields.py` 跟踪上述 5 个助手函数，将 `SessionState.GlobalCooldowns` / `SessionState.GlobalCounts` 纳入 `seat_fields.tsv` 并在 `seat_world.tsv` 显式归类；5 个函数摘要写入 `src/hack/seat_fields.lua` 的 `RETAIL_BASIS`（`seat_fields_check.py` `drift=0`）。
- `src/hack/hub_claim.lua` 的收获任务在席位上下文内调用 `ResetCooldown("UsedGardenPlot")` 清除本席防抖。

### 16.2 删除的旧补丁与残留（D050）

| 删除项 | 说明 |
| --- | --- |
| `src/hack/guest_splash.lua`、`src/hack/seat_scope.lua` | 已被席位上下文与按席冷却隔离取代；同时删除 `seat_context_game.lua` 中的 `SeatDamageMultipliers`、`SeatScopeLine`、`ObserveDamagedPowers`、`ApplyGuestSplash`、`SeatContextYield` 及 `hooks.lua` 中的 `seatScope`/`guestSplash` 优先级 |
| `src/gameplay/boon.lua` 旧 `reward.claim` 残留 | 已被每席份额表 `reward.seats` 取代，移除无调用方的旧单席回执分支 |
| `tests/stock_guest_splash.lua` 及测试/工具中 `seatScope`/`guestSplash`/`yield*` 残留 | `tests/stock_seat_damage.lua` 改为验证席位上下文下的原版 `Damage` 伤害倍率一致性；`tests/seat_context.lua` 移除旧补丁对照组断言并补充双席同帧波塞冬溅射与全套冷却函数隔离单测 |

### 16.3 实机读回（trio，`tools/seatctx/p6-live.ps1`）

`.\tools\h2t.ps1 trio run --owner p6 --expect 25m --wait 900 --cmd "& .\tools\seatctx\p6-live.ps1 -Out <dir> -Label p6"`。run 4（合并 `h2t-development` `a84f3eb` 后，视频 key `p6/live`，26.2 s）全部通过：

| 检查项 | 读回 |
| --- | --- |
| T0 注册表钩子 | `hooks names=125` 无 `seatScope`/`guestSplash`/`CalculateDamageMultipliers`/`CheckOnDamagedPowers`；`CheckCooldown`/`CheckCooldownNoTrigger`/`TriggerCooldown`/`ResetCooldown`/`CheckCountInWindow` 均为 `seatContext` |
| T1 祝福领取与跨房 | `F_Combat02` 席 1 领 `PoseidonWeaponBoon:Rare`、席 2 领 `PoseidonSpecialBoon:Common`；跨房到 `F_Combat01` 后两席 `traits/hp/mana/weapons` 完全保留，`seat2=load:12,setups:1,setup:ok` |
| T2 双席命中与冷却隔离 | `F_Combat01` 席 1 `strike 1 20`（`Brawler`，`dealt=20`，`projectiles=PoseidonSplashSplinter`，tick 3582）与席 2 `strike 2 20 special`（`Brawler`，`dealt=20`，`projectiles=PoseidonSplashSplinter`，tick 3584）相隔 2 tick 各自触发溅射，`cooldownSeat=10`；两席 `hurt` 均 `before=30 after=10 frame=true` |
| 不变量与访客呈现 | 权威 `leak=0 foreignWrite=0 staleContext=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0`；两访客木偶 18、`viewGuardErrors+0`、`hudLocalHp=30/hudAuthHp=30`、隔离计数全 0；真实 `Saved Games\Hades II`（13 个文件）`equal=true` |
