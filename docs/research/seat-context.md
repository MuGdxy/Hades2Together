# 席位即英雄：根因盘点与统一机制（seatctx 研究）

研究任务 `seatctx`（coop b89e713d）。产出：本文、`tools/research/hero_refs.py`（可复跑的盘点）及其数据、测试探针 `tools/dual/seatctx.lua`（不进 `src/`）、离线测试 `tests/dual_seatctx.lua`。证据版本：已安装 Steam 版 `Content/Scripts`，摘要 `3bfc0b4f858fc28f…`（`hero_refs_summary.md` 首行给出完整值）。

> **实施状态（P1，分支 h2t-seat-context-p1）**：§3.1 的 `resume` 切点（触发器主语、`thread` 继承、`wait` 后恢复、`notify`/嵌套派发）、`Damage` 同步作用域、泄漏/串写/`staleContext` 计数、§6 P1 已在产品模块 `src/hack/seat_context.lua` 实现，说明见 `docs/seat-context.md`。与本文的差异：没有主语的顶层任务取“代表席位”（D049，默认编号最小的存活席位），不再固定为首席；`dispatch` 识别在没有 `debug.getinfo` 时降级为调用形状（§8 第 6 条的替代方案）；§3.1 的守卫只保留存档与 HUD 雏形（P3）。P2–P7 未做。探针 `tools/dual/seatctx.lua` 在产品模块存在时不再自己切换，只保留 `grant`/`prep`/`watch`/`aggro` 等测试命令。

## 0. 结论

1. **lead 的根因 1 成立，而且比“4870 处引用”更深。** 原版只有一张“那个英雄”的表 `CurrentRun.Hero`，而且原版脚本不是通过参数、而是通过全局状态去找它：
   - 直接写 `CurrentRun.Hero` 的 4870 处（101 个文件）；
   - 数据需求里的路径 `{"CurrentRun","Hero",…}` 1478 处（100 个文件），在 `IsGameStateEligible` 时按当时的 `CurrentRun.Hero` 求值；
   - 不带单位参数、内部读 `CurrentRun.Hero` 的原版助手函数调用 2028 处（`HeroHasTrait`、`GetTotalHeroTraitValue`、`ManaDelta`、`SetPlayerInvulnerable`……）；按“函数体读 `CurrentRun.Hero` 且参数里没有单位”统计，这样的函数共 1274 个，被调用约 9700 次；
   - 英雄状态还散在世界表里：`MapState`/`SessionMapState`/`SessionState` 中有 103 个字段主要由 A 类函数读写（武器蓄力、变身、冲刺、法术、匕首标记……），外加文件级局部变量（`CombatLogic.lua:1904 local recentHeroDamage`，无敌帧累计）。

   我们把访客做成“不是 `CurrentRun.Hero` 的英雄单位”，于是所有以“那个英雄”为主语的原版规则都把访客当成了别的东西。六个症状都是这一个原因：

   | 症状 | 原版位置（以“是不是那个英雄”分支） |
   | --- | --- |
   | 访客伤害 ×10 | `CombatLogic.lua:566` `NonPlayerMultiplier and attacker ~= CurrentRun.Hero` |
   | 敌人只打首席 | `EnemyAILogic.lua:5372 GetTargetId` 取 `CurrentRun.Hero.ObjectId` |
   | 访客受击无无敌帧、无难度减伤 | `CombatLogic.lua:1325 if victim == CurrentRun.Hero`（否则走 `DamageEnemy`），`:1237` 简单模式、`:1757` 无敌帧线程 |
   | 访客祝福大多不生效 | `PowersLogic.lua:148` `attacker == CurrentRun.Hero` 后遍历 `CurrentRun.Hero.Traits`；`GetHeroTraitValues` 等只读首席 |
   | 出招方向错 | 设备绑定（根因 3），另见 D044 |
   | 石榴菜单崩溃 | **推断，本研究未复现**：石榴（`StackUpgrade`）菜单按 `CurrentRun.Hero` 的特质构建（`UpgradeChoiceLogic.lua:330` 等，D 类）；访客英雄表又缺少原版 `SetupHeroObject` 与 `UpdateHeroTraitDictionary` 建立的字段。run1 中缺这两样的访客表在原版代码里报 `ipairs(nil)`（§7.2） |

2. **推荐机制：席位上下文（seat context）。** 把“谁是那个英雄”从一张固定的表变成**每个 Lua 任务的上下文值**：任务开始时由派发边界决定，`wait` 让出时记住，恢复时还原。A 类原版规则不改一行，对每一席自动成立。切换点只有原版调度器的一个函数 `resume`（`Main.lua:157`）加一个同步入口 `Damage`；另有两个守卫（存档按主席、HUD 按本窗口席位）。

3. **实机探针证明了三条 A 类机制**（§7）：访客受击走 `DamageHero` 并得到它自己的无敌帧；访客自己的宙斯祝福在命中时施加效果；在不经 `seat_scope` 的情况下伤害倍率为 1。首席的同类行为不变。探针同时暴露了两个必须在产品里解决的点：
   - 引擎不按名字调用全局 `dispatch`，切换必须放在 `resume`；
   - 同步作用域里的 `wait` 会泄漏上下文，所以上下文必须按任务保存。

## 1. 盘点

### 1.1 方法

`python tools/research/hero_refs.py`（约 2 秒）扫描已安装脚本，输出：

- `tools/research/hero_refs.tsv`：逐处一行，列为文件、行、形式、所在函数、字段、是否身份比较、类、子类、判定规则、源码；
- `tools/research/hero_refs_summary.md`：计数、各类的首要文件/函数/字段、世界表字段；
- `tools/research/hero_state_fields.tsv`：`MapState`/`SessionMapState`/`SessionState` 字段按使用函数的类别计数。

分类按规则自动完成：文件角色、所在函数名、该行模式，第一条命中的规则决定，每行记录命中的是哪条规则。

**准确率**：调规则时看过两个样本（种子 20261201、7，共 240 行）。规则定稿后，另抽种子 99 的 100 行逐行人工复核，见 `tools/research/hero_refs_audit.tsv`：92 行正确、8 行错。错误多数是 RoomLogic/EncounterLogic 里按英雄的规则被判成了 C，例如 `GetDoorHealAmount`、`StartRoom` 的 `ApplyTraitSetupFunctions`、`GiveLoot`。所以下面的 A 类数字偏保守，C 类偏多。

“身份比较”专指 `== CurrentRun.Hero`、`~= CurrentRun.Hero` 以及对其 `ObjectId` 的比较，共 204 处：直接比较表 154 处，比较 `ObjectId` 50 处。lead 说的 190 处与此口径接近。

### 1.2 数字

| 形式 | A 主语 | B 选择 | C 全局 | D 呈现 | X 调试/注释 | 合计 | 文件 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `CurrentRun.Hero` | 2598 | 350 | 1480 | 325 | 117 | **4870** | 101 |
| 需求路径 `"CurrentRun","Hero"` | 718 | 0 | 757 | 0 | 3 | 1478 | 100 |
| 隐式助手调用 | 1003 | 92 | 655 | 262 | 16 | 2028 | 98 |
| 文件级英雄状态 | 10 | 0 | 0 | 0 | 0 | 10 | 1 |
| **合计** | **4329** | **442** | **2892** | **587** | 136 | 8386 | |

身份比较 204 处：A 168、B 9、C 23、D 3、X 1。

各类的子类：

| 类 | 子类 | 数量 | 说明 |
| --- | --- | ---: | --- |
| A | rule | 2766 | 规则本体 |
| A | fx | 835 | 该英雄事件的反馈演出：音效、闪光、受击动画 |
| A | eligibility | 718 | 祝福、武器等数据需求 |
| A | state | 10 | 文件级英雄状态 |
| B | target | 125 | 敌人选目标 |
| B | camera | 143 | 镜头 |
| B | select | 146 | 交互者、拾取者 |
| B | nearest | 28 | 离英雄最近的点 |
| C | story | 2256 | 剧情、过场、营地演出 |
| C | run | 636 | 存档补丁、出发/结束、遭遇、进度 |
| D | view | 585 | HUD、菜单、屏幕、文字 |

### 1.3 各类典型位置与我们已遇到的症状

| 类 | 典型文件:行（函数） | 已遇到的症状 |
| --- | --- | --- |
| **A 主语**：处理某个具体英雄的事件或状态 | `CombatLogic.lua:566/575/745/748`（`CalculateDamageMultipliers`）、`:1325`（`Damage` 英雄分支）、`:1905`（`CheckInvulnerabilityFrameTrigger`）、`:1999`（`SetPlayerInvulnerable`）、`:3149`（`OnWeaponFired` → `CheckPlayerOnFirePowers`）；`PowersLogic.lua:68–215`（`CheckOnDamagedPowers`）；`TraitLogic.lua:372–510`（`GetTotalHeroTraitValue`/`GetHeroTraitValues`/`HeroHasTrait`/`AddTraitToHero`）、`:600`（`UpdateHeroTraitDictionary`）；`ManaLogic.lua:203`（`ManaDelta`）；`HealthLogic.lua`（`Heal`）；`DeathLoopLogic.lua:2`（`KillHero`） | ×10 伤害；无无敌帧、无难度减伤、受击走 `DamageEnemy`；祝福不生效（溅射另打补丁）；访客的魔力、蓄力、死亡挑战都读首席 |
| **B 选择**：从世界里选一个英雄 | `EnemyAILogic.lua:5372`（`GetTargetId`）、`:44`（`FollowAI`）及全文件 98 处距离/目标；`InteractLogic.lua:303`（`OnUsed`，`UserTable`）、`:621`（`UseLoot`）、`:1042`（`UseConsumableItem`）；镜头 `PanCamera`/`LockCamera` 143 处；`FamiliarLogic.lua`（宠物跟随） | 敌人只打首席；拾取、交互只认首席，`stock_reward.lua` 另行指定受益席 |
| **C 全局**：run 级或世界级状态借用了英雄表 | `PatchLogic.lua`（`DoPatches` 131 处，存档迁移）；`RunLogic.lua`（`StartNewRun`、`RequestSave` 2717）；`RoomLogic.lua:1647`（`SetupHeroObject`）、`LeaveRoom`；`HubPresentation`/`PresentationBiome*`/`RoomPresentation`（过场） | 首席倒地即全队结束（`primary_down.lua` 维持）；存档必须按主席 |
| **D 呈现**：只对本窗口的本席有意义 | `HUDLogic.lua:333`（`UpdateHealthUI`）、`:892`（`UpdateManaMeterUIReal`）、`UpgradeChoiceLogic.lua:330`（`CreateUpgradeChoiceButton`）、`TraitLogic.lua:2353`（`FormatExtractedValue`）、`SpellScreenLogic`、`TalentScreenLogic`、`KeepsakeLogic`（图标） | 石榴（升级）菜单按首席数据构建；访客 HUD 要 own_seat 写回 |

**另一层：不在英雄表上的英雄状态。** 103 个世界表字段，70% 以上的使用都在 A 类函数里，完整列表见 `hero_refs_summary.md` 末节。例如：

- `MapState.WeaponCharge` 38/42、`MapState.TransformArgs` 32/32、`MapState.EquippedWeapons` 42/62、`MapState.HostilePolymorph` 30/40；
- `SessionMapState.SprintActive`、`SessionMapState.OriginMarkers`、`SessionMapState.DrinkCritCharges`；
- `MapState.MarkedDaggerTargetId`、`MapState.AttachedStormTargetId`；
- `SessionMapState.ChargeStageManaSpend`。

它们决定复杂武器、变身、冲刺类祝福的行为。只切换 `CurrentRun.Hero` 时，两席会共用这些字段（处理见 §6 P4）。

**引擎层的“唯一玩家”。** 有些原版调用没有 Id，直接作用于本机玩家：`AddInputBlock` 273 处、`RemoveInputBlock` 286 处、`IsControlDown` 18 处、`IsInputAllowed` 14 处，以及震动、屏幕效果。它们属于根因 3：意图绑在设备上。在访客上下文里调用 `AddInputBlock` 会挡住权威本机玩家的输入，处理见 §6 P7。

## 2. 主语从哪里进入 Lua：派发边界

读 `Main.lua` 的调度器可知，原版所有 Lua 任务都经过同一个函数：

| 入口 | 原版位置 | 行为 |
| --- | --- | --- |
| 引擎触发器 `OnHit`、`OnWeaponFired`、`OnWeaponCharging`、`OnProjectileDeath`、`OnEffectApply`、`OnUsed` 等 | `Main.lua:246 dispatch(func, triggerArgs)` → `getCoroutine()` → `resume(co, _threads, func, triggerArgs)` | 每个触发器一个新任务 |
| `thread(f, …)` | `Main.lua:413` → `resume(co, _threads, f, …)` | 新任务 |
| `wait`/`waitUnmodified`/`waitUntil` 之后继续 | `Main.lua:501 update` → `resume(threadInfo.thread, _workingThreads)`；`Main.lua:261/282 notify` → `resume(listener.Thread, …)` | 继续旧任务 |
| 同步调用 | `Damage(victim, args)`（`CombatLogic.lua:1138`），以及 Lua 直接调 Lua 的地方，例如陷阱、反击、`thread(Damage, …)` | 不经调度器 |
| 每帧直接调用，没有任务 | `update` 里的 `FrameState.DeferredPresentation`、`RequestUpdateHealthUI`（`Main.lua:470–477`），以及 `SessionMapState.PresentationQueue`（`Main.lua:520–527`） | 在主线程里执行，没有任务上下文 |

触发器参数里已经带着主语：

- `OnHit`：`Victim`、`AttackerTable`、`AttackerId`（`CombatLogic.lua:3424–3446`）；
- 武器类：`OwnerTable`、`triggeredById`（`CombatLogic.lua:3142`、`3032`）；
- `OnUsed`：`UserTable`，`TriggeredByTable` 是被用的物件（`InteractLogic.lua:303–306`）。

实机发现（run1，§7）：引擎**不按名字调用全局 `dispatch`**。它保存的是 `Main.lua` 定义的那个函数，包装全局 `dispatch` 的计数始终为 0。`resume`、`thread`、`notify` 在函数体内按名字查全局 `resume`，所以 `resume` 是唯一可靠的切点。在 `resume` 里，可以用调用者是否为 `Main.lua` 的 `dispatch` 函数来识别“这是触发器任务的开始”，实现是 `debug.getinfo(2,"f").func`。

## 3. 推荐机制：席位上下文

### 3.1 规则

- **上下文是每个任务的值。** 进入 `resume` 时把 `CurrentRun.Hero` 设成该任务的英雄，执行到它让出或结束，记下那一刻的 `CurrentRun.Hero`，再还原调用者的值。
- **任务开始时取哪个英雄：**
  - 从 `dispatch` 开始（引擎触发器）：取 `triggerArgs` 指名的席位英雄，依次看 `Victim`、`AttackerTable`、`OwnerTable`、`UserTable`、`TriggeredByTable`、各 Id；若指名的是首席，同样切回首席，以防在访客作用域内同步触发引擎事件；都没有指名时继承调用者。
  - 从 `thread()` 开始：继承发起任务的上下文。
- **任务继续时**（`wait`/`waitUntil`/`notify` 之后）：恢复它让出时的上下文。若那一席已经离开，例如换了房间，就回到主席，并计入 `staleContext`。
- **同步调用作用域**：`Damage(victim, args)`。受害者是席位英雄时用受害者；否则攻击者是席位英雄、受害者不是首席时用攻击者；否则不切换。同步作用域要保存并恢复调用者的值；作用域里发生 `wait` 时，由上一条按任务保存，不泄漏给别人。产品中这一类的候选还有 `Heal(unit)`、`KillHero(victim)`、`AddTraitData(unit)`，即带单位参数的原版入口，数量很少。
- **守卫**：
  - C 类入口强制首席：`RequestSave`/`SaveCheckpoint`/`Save`、`StartNewRun`、`LeaveRoom`、`DoPatches`、剧情入口；
  - D 类入口强制本窗口席位：`UpdateHealthUI`、`UpdateManaMeterUI`、`UpdateLifePips` 等 HUD 与菜单构建；
  - 守卫是白名单，按入口函数写，不按引用写。

### 3.2 为什么这样能让 A 类“自动成立”

A 类代码的主语就是正在处理的事件的主语：受伤的、出招的、命中的英雄。原版里这个主语恰好总是 `CurrentRun.Hero`，所以原版直接读全局。只要在事件进入 Lua 时把全局设成这次事件的主语，所有下游函数都读到正确的英雄，包括：

- 1274 个隐式助手函数；
- 718 条数据需求；
- 168 处身份比较；
- 事件里 `thread` 出去、`wait` 之后才读 `CurrentRun.Hero` 的代码，例如无敌帧线程 `CombatLogic.lua:1923` 的 `wait` 之后调用 `SetPlayerVulnerable`。

我们不需要知道 4870 处各自在做什么，只需要在派发边界上把主语交对。

### 3.3 协程、嵌套与延迟读取

| 情形 | 行为 | 证据 |
| --- | --- | --- |
| 任务在 `wait` 后恢复 | 恢复让出时的英雄 | `tests/dual_seatctx.lua`：两席任务交错恢复，记录顺序为 `g0=guest h0=host h1=host g1=guest g2=guest h2=host g3=guest …`；实机无敌帧线程在 `wait(1.3)` 后清掉的是访客自己的标志 |
| 访客任务 `notify` 唤醒一个首席任务 | 被唤醒的任务以首席恢复，返回后访客任务继续 | 同一测试中的 `h2=host g3=guest` |
| 嵌套派发（访客作用域内同步触发引擎事件） | 按该事件的主语切换，结束后还原 | 同一测试中的 `nestedHost=host nestedNone=guest` |
| `thread` 内部延迟读取 | 子任务继承父任务；`wait` 之后仍是该席 | 同一测试中的 `child=guest` |
| 同步作用域里的 `wait` | 作用域的英雄随任务保存，外面看不到 | 测试 `t0=host in0=guest in1=guest t1=host`；实机 run1 修正前，这种情况泄漏了访客，导致 H2T 重建访客单位（§7.2） |
| 报错 | 调度器的 `assert` 抛出；包装层先还原再重抛（探针可改为只记录） | 测试 5；实机 run1 记到 17 条（§7.2） |
| 每帧直接执行的队列（`PresentationQueue`、`DeferredPresentation`） | 不在任务里，按主席执行 | 读源码得出。需要按席执行的入队点在入队时记下席位，目前只见于伤害数字，D 类 |

**性能**：

- 离线基准：每次派发不切换约 2.0 µs，切换约 4.7 µs（luatex，含原版 `dispatch`/`resume` 本身）。
- 实机 run2：两席战斗约 60 s 内，任务开始 2743 次、继续 836 次，约每秒 60 次，加上的开销远低于 1 ms/帧。

若再加上 103 个世界表字段的随席交换（§6 P4），每次真正切换约多 100 次赋值，只在上下文变化时才做。

### 3.4 与其它方案比较

| 方案 | 覆盖 | 协程 | 维护 | 结论 |
| --- | --- | --- | --- | --- |
| **派发边界的席位上下文（推荐）** | 所有 A 类，含隐式助手、数据需求、线程 | 按任务保存，安全 | 1 个切点 + 1 个同步入口 + 守卫白名单 | 推荐 |
| 逐函数包装（现 `seat_scope.lua`） | 只覆盖被包的函数，下游同步调用；1274 个隐式函数要逐个判断主语 | 不能跨 `wait`，作用域里遇到 `wait` 会泄漏，现实现拒绝叠加 | 每个症状一个包装 | 正是现状的问题 |
| 每席私有 `_ENV`（现 `guest_splash.lua`） | 只覆盖被复制的那一个函数；它调用的函数仍在全局环境里，所以要逐个重写助手（`guest_splash` 已重写 `GetHeroTraitValues` 等） | 复制的函数可以 `wait`，但写 `CurrentRun.*` 会写进假表 | 每函数一份 `string.dump` 复制 | 不可扩展 |
| 访客按帧轮换成 `CurrentRun.Hero` | 引擎事件随时到达，不按帧归属 | 等价于没有上下文 | — | 错 |
| 代理表：`CurrentRun.Hero` 设为转发到当前席位的代理 | 与推荐方案相同（仍需“当前席位”） | 同推荐方案 | 身份比较需要 `__eq`；`pairs`、`rawget`、`DeepCopyTable`、存档、`AttachLua` 的表身份都会出问题 | 只是更脆弱的切换手段 |
| 改写原版脚本源码（把 `CurrentRun.Hero` 换成函数） | 全部 | 同推荐方案 | 4870 + 1478 + 2028 处，每次游戏更新都要重做；C/D 仍需区分 | 不可维护 |
| 原生多玩家（引擎本地玩家数组长度 2） | 输入层可用；Lua 仍是单英雄 | — | 原生工作量大 | 只解决根因 3 的一部分 |

## 4. B 类的多席语义（建议，标 ★ 的需要用户拍板）

1. **敌人选目标。** 探针证明可行：敌人的 AI 任务以“目标席位”作为上下文继续，原版 `GetTargetId`、距离判断等 98 处 B 类读取就自动指向那一席。实机 run1：`aggro 2` 后敌人改打访客，访客走 `DamageHero` 8 次。规则建议：
   - 选目标的时机沿用原版 `GetTargetId` 被调用的时机。
   - 候选是存活、可被瞄准（`UntargetableFlags` 为空）的席位英雄。★ 打法：默认“最近者”，与原版对单英雄的距离逻辑一致；可选“仇恨”，即最近对它造成伤害的席位，带衰减。
   - 选定后把该 AI 任务的上下文设为那一席，直到下一次 `GetTargetId`。
   - `TargetPlayer`、`TargetDistanceFromPlayer` 等数据字段都按“该任务的英雄”解释，不改数据。
   - 原 roadmap 的 `SetAggroTargets` 由此实现，不另立接口。
2. **拾取与交互。** `OnUsed` 的 `UserTable` 就是主语，按它切换后 `UseLoot`、`UseConsumableItem` 自动给使用者。★ 掉落归属：每人独立的原版奖励（用户规则）意味着每席各自一份；`stock_reward.lua` 现有的“每席一份机会”保留，执行原版授予时在该席上下文内调用。
3. **镜头。** 镜头属 D，每个窗口跟本席。权威窗口跟主席；专用服务器（`serve`）的权威窗口跟谁 ★，建议框住全部存活英雄（roadmap 的 `SetCamera`）。
4. **剧情、NPC 对话、过场（C.story）。** 世界里只生效一次（D025）。★ 演出时站位、朝向用哪位英雄：建议用主席，过场期间其它席冻结或隐藏。
5. **倒地与全队结束。** `KillHero` 在该席上下文里执行，作用于该席自己（A）；只有全部席位倒下时才走原版死亡流程，这是 C 级的结束，`primary_down.lua` 的现有规则保留。★ 首席倒地而访客存活时，C 类“那个英雄”由谁代表：建议换成任一存活席，或保持首席表但标记倒地，后者即现状。

## 5. 现有补丁的处置

| 文件（行数） | 现在做什么 | 机制落地后 |
| --- | --- | --- |
| `seat_scope.lua`（82）及 `Game:SeatDamageMultipliers`/`InstallSeatScope` | 包 `CalculateDamageMultipliers` | **删除**：由派发边界覆盖，实机 run2 在绕过它的情况下倍率为 1 |
| `guest_splash.lua`（82）及 `CheckOnDamagedPowers` 包装 | 私有 `_ENV` 复刻波塞冬溅射 | **删除**：由 `CheckOnDamagedPowers` 在攻击者上下文内运行覆盖（实机：宙斯祝福生效） |
| `guest_boon.lua`（238） | 重写抽祝福逻辑：稀有度、依赖、需求 | **大部分删除**：在该席上下文内调用原版 `SetTraitsOnLoot`/`GetEligibleUpgrades`；只保留“一次掉落每席一份机会”的分发 |
| `stock_boon.lua`（559） | 菜单 ↔ 权威数据、访客授予、持有表恢复 | **合并缩减**：授予改为在该席上下文内调用原版 `AddTraitToHero`；菜单部分归 D；持有表恢复改为“每席英雄表随 run 保存” |
| `stock_reward.lua`（312） | 任一席位的拾取与选择（D037） | **保留接口，缩减内部**：拾取按 `UserTable` 主语执行 |
| `primary_down.lua`（427） | 倒地、全队结束、`GetTargetId` 过滤 | **保留 C 部分**：倒地语义是产品规则；`Down.target` 由 B 类选目标取代 |
| `guest_transition.lua`（36）、`guest_input.lua`（237） | 访客单位绑定与 HP 携带 | **保留**；访客英雄表须经原版 `SetupHeroObject` 的每房字段与 `UpdateHeroTraitDictionary`，在该席上下文内执行（§7.2 的错误即缺这一步） |
| `own_seat`/HUD 写回（`Game:ApplyOwnHud`） | 访客窗口 HUD | **保留**（D，访客进程侧，D040/D041） |
| `hits.lua`、`god.lua` 等 dual 工具 | 测试 | 保留 |

合计可删或缩减约 1000 行（`seat_scope` 82 + `guest_splash` 82 + `guest_boon` 约 200 + `stock_boon` 约 300 + `primary_down.target` 约 20 + `game.lua` 中相应的安装与包装）。

## 6. 实施计划（每阶段按机制验收）

| 阶段 | 内容 | 验收（读回，D038） |
| --- | --- | --- |
| P1 上下文核心 | `src/hack/seat_context.lua`：`resume` 切点（含 `dispatch` 识别）、`Damage` 同步作用域、首席/席位登记、泄漏检测与计数；只在权威端安装 | 离线：原版 `Main.lua` + `CombatLogic` 回放，覆盖本文 §3.3 全部情形（即 `tests/dual_seatctx.lua` 的产品版）；实机：一场 bots 战斗中 `leak=0`、`foreignWrite=0`、`caught=0`，每步结束时 `CurrentRun.Hero` 为首席 |
| P2 席位英雄完整性 | 访客英雄表在该席上下文内走原版 `SetupHeroObject` 的每房部分和 `UpdateHeroTraitDictionary`；访客授予用原版 `AddTraitToHero` | 读回：每席英雄的键集合与首席相同（白名单差异除外）；每席 `HeroTraitValuesCache` 由原版构建；在访客上下文内运行原版时零报错 |
| P3 守卫 | C 入口白名单（存档、出发/结束、换房、补丁、剧情）强制首席；D 入口白名单强制本窗口席位；H2T 自身读 `CurrentRun.Hero` 的地方（`game.lua`、`stock_boon.lua`、`guest_gate.lua`、`guest_input` 的 `InputOwner` 等）改为显式的首席或本窗口席位访问器（§7.1 注意） | 读回：各守卫计数；存档内容中 `CurrentRun.Hero` 是首席，用 `AllowSaveLoad=true` 的独立包核对；权威 HUD 只显示首席 |
| P4 世界表英雄状态 | 103 个字段与 `recentHeroDamage` 随席交换，在上下文变化时进行，换房时按原版重置 | 机制验收：同一武器机制（蓄力 `MapState.WeaponCharge`、冲刺 `SessionMapState.SprintActive`）两席同时使用、互不干扰（读回各席值） |
| P5 B 类 | 敌人 AI 任务按目标席位作上下文（★ 规则）；`OnUsed` 按使用者；镜头 | 读回：敌人攻击分布到各席（`hurt` 行按受害席统计）；拾取的受益席等于 `UserTable` |
| P6 删除补丁 | 删 `seat_scope`、`guest_splash`，缩减 `guest_boon`/`stock_boon` | 原有测试改成按机制断言后全部通过：`stock_seat_damage`、`stock_guest_splash` 改为“任一祝福在访客上下文内生效” |
| P7 输入隔离（根因 3 交界） | 访客上下文内的 `AddInputBlock`/`IsControlDown` 路由到该席输入 | 读回：访客技能的输入阻断不影响首席输入采样 |

## 7. 探针与实机读回

探针在 `tools/dual/seatctx.lua`，由 `authority-probe.lua` 驱动，命令写入 `dual-seatctx.txt`。探针用 `dual god all lock` 锁血但照常计算伤害；`scope bypass` 让 H2T 的 `seat_scope` 直接调原函数（计数 `scopeBypassed`）。

### 7.1 run2（修正后的探针，提交 7366c4c）

**运行条件**：

- 2026-12-01 22:00，独立包 `dual-seatctx`，F_Combat01，两席 `dual god all lock`。
- 流程是 `tools/dual` 的 CLI，脚本见报告；视频 `videos/seatctx-20261201-220347.mp4`（99 s）。
- 数字来自 `dual-seatctx-state.txt`、`dual-seatctx.tsv`、`dual-hits.tsv`。`hit` 行按攻击者 id 统计：首席 40000，访客 1000002。原因见下面的“注意”。

| 机制 | 上下文关闭（原版现状） | 上下文打开 | 首席 |
| --- | --- | --- | --- |
| 访客受击走哪一支 | `dual hurt 2 20` → `DamageEnemy`，无 `iframe:2` | `dual hurt 2 20` → `DamageHero`（访客 HP 计入英雄分支）；整段 `DamageHero:2=14`：1 次 hurt，13 次法师真实命中 | 一直走 `DamageHero` |
| 访客无敌帧 | 无 | `iframe:2 on/off` 2 次，一次约 1.3 s；由原版 `CheckInvulnerabilityFrameTrigger` 线程在 `wait` 后关闭，关的是访客自己的标志 | `iframe:1 on/off` 4 次，与访客互不影响 |
| 伤害倍率（H2T `seat_scope` 被绕过，`scopeBypassed=82`，`seatScope enter=1` 不变） | 访客 `WeaponStaffSwing` base 20 × **10** = 200（6 击） | 访客 Swing/Swing2/Swing3 = 20/25/60，**倍率 1**（13 击） | 首席同样 20/25/60，倍率 1 |
| 命中触发型祝福 | —（未授予） | `grant 2 ZeusWeaponBoon`：原版 `AddTraitToHero` 在访客上下文内执行，读回访客 1 层、首席 0 层。访客命中后 `DamageEchoEffect` 由访客施加 **10 次**，`ZeusEchoStrike` 以访客为攻击者打出 80 | 首席未持有，施加 0 次 |
| 敌人选目标（B，演示） | 法师只打首席（11:1） | `aggro 2`：3 个敌人 AI 任务以访客为上下文，窗口内法师命中访客 8、首席 11 | — |

**切换计数**（全程，打开约 60 s）：

- 派发：`dispatch=1825`，其中切换 `dispatchSwitch=644`；
- 任务：`taskStart=2743`，其中以访客开始 `taskStartGuest=1063`；
- 继续：`resume=836`，其中切到访客 `resumeToGuest=262`、切回首席 `resumeToPrimary=2`；
- 异常计数全部为 0：`leak`、`foreignWrite`、`caught`、`staleContext`，结束时 `openScopes=0`；
- 访客单位全程是同一个（1000002），清场后 `encounterDone=true rewards=1`。

被切换的原版触发器（`handlers`）：

- `OnHit`（CombatLogic:3425）41 次；
- `OnProjectileDeath`（3717）33 次；
- `OnEffectApply`（4310）253 次，`OnEffectCleared`（4410）75 次；
- 武器类：`OnWeaponFired`（3143）、`OnWeaponCharging`（3033）、`OnWeaponChargeCanceled`（3084）、`OnWeaponClipEmpty`（3118）、`OnWeaponFailedToFire`（2941）；
- `OnUnitCollision`（2536）；
- 访客虚拟手柄的 `OnControlPressed`/`OnControlReleased`（HUDLogic:92、WeaponLogic:2019）。

所以控制事件也带着席位：`OnControlReleased "Attack2"` 读的是访客自己的武器。HUDLogic:92 是 D 类的自动隐藏，属于 P3 守卫的范围。

**注意（自身工具也是这类代码）**：`hits.lua` 用 `CurrentRun.Hero` 认出席 1。在访客上下文里它把访客的命中记成了席 1：B 段 `hit`、`hurt` 行的席号列给的是 1，攻击者/受害者 id 列是 1000002。我们自己的适配层同样有这样的读取，`game.lua` 18 处、`stock_boon.lua` 10 处、`guest_gate.lua` 8 处……P3 需要一并审计，改为显式的“首席”或“本窗口席位”访问器。

**真实存档**：`isolation.py compare` 前后一致，exit 0。

### 7.2 run1（第一版探针，提交 6c787e2）发现的两个问题

视频 `videos/seatctx-20261201-220356.mp4`。这一轮同样证实了：上下文关闭时访客 ×10（Brawler 200/250、Guard 200），以及打开后访客受击走 `DamageHero`、有无敌帧、宙斯祝福生效。另外暴露了两个问题：

1. **引擎不按名字调用全局 `dispatch`**：包装计数为 0。切换在那一轮只来自 `Damage` 作用域。修正：在 `resume` 里按“调用者是 `Main.lua` 的 `dispatch`”识别触发器任务的开始。
2. **同步作用域中的 `wait` 泄漏了上下文**：retail `Damage` 在作用域里让出，访客留在 `CurrentRun.Hero` 上，`depthLeak=2`。H2T 的 `guest_input` 以为 run 的英雄变了，于是重建访客单位（1000002 → 1000010）。新表没有经过 `UpdateHeroTraitDictionary`，随后访客上下文里的原版代码报错 17 次：`PowersLogic:136`、`WeaponLogic:20` `ipairs(nil)`，被探针的 `catch` 记录。修正：上下文按任务保存，在让出时记下，在恢复时还原（§3.1）。这一点也说明了 P2 的必要：每张席位英雄表都必须经过原版的英雄初始化。

## 8. 风险与需要用户决定的问题

风险：

1. **引擎读 `CurrentRun.Hero`。** exe 里有 `CurrentRun`、`Hero` 字符串，位于暂停菜单的检查点判断和存档字段表附近。在访客作用域里如果触发引擎读取（例如存档），会读到访客。由 P3 守卫处理，需要在允许存档的独立包里验证一次。
2. **原版报错在访客上下文里才暴露。** 例如 run1 中重建后的访客缺缓存，报出 17 条错误。产品必须先完成 P2，`caught` 计数作为门槛。
3. **世界表英雄状态（P4）不做**：两席同时使用复杂武器或变身会串。
4. **每帧直接执行的演出队列不在任务里**：需要在入队时记下席位（D 类，影响小）。
5. **工具链冲突**：`hits.lua` 会把不在顶层的包装反复重包。探针采用“只包一次”，并让 `hits.lua` 通过 `onBranch` 钩子报告受击分支。产品安装顺序要固定。
6. **`debug` 库**：`debug.getinfo` 用于识别 `dispatch`。Hell2Modding 环境提供该库，`guest_splash` 已在用；若将来不可用，可改为在加载期替换 `Main.lua` 的 `dispatch` 本身（需在 `Main.lua` 之后、引擎取用之前安装，待验证）。

需要用户决定（★）：

- 敌人选目标规则：最近者，还是仇恨；
- 首席倒地时 C 类“那个英雄”由谁代表；
- 剧情和过场的站位英雄，以及其它席位在过场中的处理；
- 专用服务器的权威窗口镜头；
- 是否接受按 §6 的分阶段替换。替换期间 `seat_scope`/`guest_splash` 与新机制并存一个阶段，用开关切换对比。

## 9. 根因 2、3 的确认（不展开）

- **根因 2（访客进程跑完整原版再做减法）**：本研究里所有 A 类规则都只需要在权威一个进程里按席执行。访客进程不需要执行任何 A/B/C 类规则，只呈现状态并做本席预测，与 D040/D041 一致。D 类按本窗口席位执行，正是访客进程该做的部分。
- **根因 3（意图绑在设备上）**：引擎层 `AddInputBlock`、`IsControlDown` 等没有 Id 的调用，以及 `UseMouse` 一类配置，作用于本机设备，无法由 Lua 上下文切换修正。这与 D004/D037/D044 的方向一致：设备只产生通用输入值，按席路由；P7 是两者的交界。
