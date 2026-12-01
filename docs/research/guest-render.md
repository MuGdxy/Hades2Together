# 访客原生呈现可行性研究（D028）

> **Lead 复核（2026-12-01，以本节为准）。** 下文 §1–§8 是研究者原稿，保留作证据索引；与本节冲突处以本节为准。依据是用户的联机要求：每人在自己的窗口里看到并操控同一个权威原版世界，按公网设计（D031），先在本机跑多客户端（D032），先做覆盖各类内容的可行性探针（D034）。
>
> 1. **引用修正。** `StartEncounter` 另有门遭遇入口 `RoomLogic.lua:789`；`SetupPreActivatedEnemies` 另有 `RoomLogic.lua:1500` 调用点。`EncounterLogic.lua:14-38` 的 Artemis 例子在 `IgnoreAI` setup 之后又 `thread(SetupAI, newUnit)`，只能说明 IgnoreAI 推迟了 AI，不能证明单位惰性。`SetupUnit` 在 `RoomLogic.lua:3465` 负责 `LoadPackages` 和语音库，不经 setup 的木偶遇到带 `LoadPackages` 的单位（Boss 等）时，访客端要自己加载资源包。`BlankObstacle + Melinoe_Mesh` 已用于名牌副本（`src/hack/nameplates.lua`），英雄木偶的剩余风险只在战斗片段、武器附件和镜头目标。
> 2. **抑制本地模拟改为默认拒绝（取代 §2.2 的七个门禁黑名单）。** guest 模式下整体替换 `StartRoom`：只做地图、本地英雄宿主、镜头和输入初始化，不进入任何 encounter、奖励、出口、`PostCombatEvents` 或 RoomEvents。另外全局包装 `StartEncounter`、`SetupUnit`、`Kill`、`SpawnRoomReward`、`UnlockRoomExits`、`RequestSave`、`SaveCheckpoint` 一类写持久状态的入口，guest 模式下拒绝并计数，验收要求全部为 0。漏掉一个 `RoomEvents` 入口只会少一点演出，而不会悄悄开战或写档。
> 3. **覆盖面（取代 §4 的“第二期”划分）。** 可行性探针按类别各验一个代表：单位（敌人、英雄）；世界物件状态（出口门锁/解锁、奖励物出现/消失、一个可破坏物）；敌方弹体和攻击预警；本席 HUD（HP、魔力）；一个交互 UI（祝福选择：权威给出本席选项，访客在自己窗口里用原版界面选，选择经 CLI 同一后端回到权威，按用户“UI 只做呈现、逻辑可无界面调用”的边界）。任何一类卡死都要在这一阶段暴露。
> 4. **动画与特效优先走 Lua 可见事件，原生读取器只补缺。** 原生片段读取器绑定 exe 哈希，游戏一更新就失效。先在权威端包装 `SetAnimation`、`CreateAnimation`、`StopAnimation`、`CreateProjectileFromUnit`、`FireWeaponFromUnit`、`SetAlpha`、`SetScale`、`SetColor` 等 Lua 入口记录事件，量化一段真实战斗中能覆盖的片段比例；引擎内部驱动的片段（移动、武器动作）才考虑原生读取。
> 5. **本席角色用访客本地原版英雄做预测（取代 §2.3 的“隐藏冻结本地英雄”）。** 见 §10。
> 6. **快照 v2 与轨迹格式** 见 §9，为后续实现的固定接口。


结论：**有条件可行，推荐“同房间 + 真实 Thing 木偶 + 完整权威快照 + 本地模拟硬抑制”路线。** 不再尝试无宿主模型；敌人优先用未经 `SetupUnit` 的 `SpawnUnit`，英雄优先用带 `Melinoe_Mesh` 的装饰 `SpawnObstacle`。在首个实机探针证明木偶确实不进入玩法、动画可接受、英雄模型可完整播放之前，不应接入正式 `ApplySnapshot`。

证据版本为 Steam Ship v1.143476；旧原生探针及哈希见 `docs/blockers.md:20-26`。下文“未证实”均表示源码足以提出候选，但尚无本版本实机结果。

## 1. 木偶（puppet）路线

### 1.1 建议的两种宿主

| 权威对象 | 访客端宿主 | 原因 |
| --- | --- | --- |
| 敌人 | `SpawnUnit({ Name = kind, ... })`，**不调用** `SetupUnit` | 得到该单位的真实 Thing、模型与动画资源，同时避开 Lua 战斗登记和 AI 启动。原版确实先 `SpawnUnit`、再显式 `SetupUnit`，例如 `Content/Scripts/EncounterLogic.lua:14-38`。 |
| Melinoë | `SpawnObstacle({ Name = "BlankObstacle" })` 后设 `GrannyModel="Melinoe_Mesh"` | 仓库现有访客名牌已经这样创建、移动、转向并切换 `MelinoeRun`/`MelinoeIdle`（`src/hack/nameplates.lua:58-84`），符合“真实 Thing 宿主”约束。 |

首探针的 `Brawler` 确有同名 `EnemyData`，并定义 255 HP、`AggroAI` 和原版攻击片段（`Content/Scripts/EnemyData_Brawler.lua:4-50,110-138`）；这也是必须绕开 `SetupUnit`/AI 的原因。

不要生成第二个 `_PlayerUnit`：原版 `SetupHeroObject` 查找 `_PlayerUnit` 后明确断言数量不超过 1，并把唯一对象挂到 `CurrentRun.Hero`（`Content/Scripts/RoomLogic.lua:1647-1664`）。因此“第二个真正玩家单位”不安全；“装饰 Thing 上的第二个 Melinoë 模型”已有仓库路径，能否覆盖武器附件和全部战斗片段仍未证实。

### 1.2 隔离开关

| 要隔离的行为 | 首选做法 | 证据与限制 |
| --- | --- | --- |
| AI | 不调用 `SetupUnit`。若某模型必须 setup，则传 `{ IgnoreAI = true }`，它会设置 `SkipAISetupOnActivate`；真正 `SetupAI` 只在该标志为 false 时运行（`Content/Scripts/RoomLogic.lua:3240-3252,3476-3480,3557-3589`）。 | 原版 NPC 多次使用 `SetupUnit(..., { IgnoreAI = true })`（`Content/Scripts/EncounterLogic.lua:24-38,107-127`）。**未证实**：单独 `SpawnUnit("Brawler")` 是否还有引擎层自主行为。 |
| 单位碰撞 | `SetUnitProperty` 将 `CollideWithObstacles`、`CollideWithUnits` 设为 false。 | 原版演出对单位使用同样开关（`Content/Scripts/EventPresentation.lua:3615-3617`；`Content/Scripts/PresentationBiomeI.lua:217-221`）。 |
| 弹体碰撞 | `SetThingProperty(..., "StopsProjectiles", false)`；并从 `EnemyTeam`/`HeroTeam` 等玩法组移除。 | 原版演出同时关闭 `StopsProjectiles`（`Content/Scripts/EventPresentation.lua:3615-3617`）。组移除已有 `RemoveFromGroup` 用法（`Content/Scripts/EventLogic.lua:796-797`）。 |
| 受伤/死亡 | 对 Thing 调 `SetInvulnerable`；有 Lua 单位表时可用 `SetUnitInvulnerable(unit, "H2TPuppet", { Silent=true })`。 | 包装最终调用 `SetInvulnerable`（`Content/Scripts/CombatLogic.lua:2095-2114`）。 |
| 交互 | `UseableOff({ Id = puppetId })`，且不设置 `OnUsedFunctionName`。 | 原版对刚生成且 IgnoreAI 的 NPC 关闭交互（`Content/Scripts/EncounterLogic.lua:24-33,107-122`）。 |
| 遭遇计数 | 最安全是完全不调用 `SetupUnit`；它会把 `RequiredKill` 单位写入 `RequiredKillEnemies`、把所有单位写入 `ActiveEnemies`，并按 `AddToEnemyTeam` 加组（`Content/Scripts/RoomLogic.lua:3230-3260`）。 | 若不得不 setup，先在克隆表上设 `RequiredKill=false`、`AddToEnemyTeam=false`、`BlocksLootInteraction=false`，并在 setup 后断言两个登记表均无木偶 ID。 |
| 掉落/死亡副作用 | 木偶应永不进入 `Kill`；防御性地在克隆表设 `DropItemsOnDeath=false`、`MoneyDropOnDeath=nil`、`OnDeathFunctionName=nil`、`OnDeathFireWeapons=nil`、`SpawnUnitOnDeath=nil`。 | 普通敌人基类默认 `DropItemsOnDeath=true`、`BlocksLootInteraction=true`、`RequiredKill=true`（`Content/Scripts/EnemyData.lua:48-108`）；死亡路径会检查钱、死亡回调、死亡武器、生成物及必杀登记（`Content/Scripts/CombatLogic.lua:3934-3951,3983-4024,4059-4095`）。 |

`RequiredKill`、`AddToEnemyTeam`、`BlocksLootInteraction`、`DropItemsOnDeath`、`MoneyDropOnDeath`、`OnDeathFunctionName` 等是 Lua 数据表字段，没有找到等价的通用 Thing 属性 setter；它们必须在 `EnemyData` 克隆表上覆写，或通过“不调用 `SetupUnit`/`Kill`”绕开。原版也会为演出靶子在 setup 前设 `RequiredKill=false`、`MoneyDropOnDeath=nil`（`Content/Scripts/EncounterLogic.lua:153-165`）。

### 1.3 位置、朝向与动画

- 位置：现有实现已逐帧 `Teleport` 装饰 Thing（`src/hack/nameplates.lua:69-73`）。
- 朝向：现有实现用 `SetAngle`（`src/hack/nameplates.lua:81-84`）；原版也用 `SetGoalAngle`/`AngleTowardTarget`（`Content/Scripts/RoomLogic.lua:3322-3329`）。
- 片段名：`SetAnimation({ DestinationId=id, Name=clip })` 是原版常规接口；例如角色演出见 `Content/Scripts/EventPresentation.lua:1473-1481`。旧只读探针已读到 `Melinoe_Staff_Idle`、`Enemy_Brawler_Move` 及各自局部时间（`docs/blockers.md:22-23`）。
- 时间 seek：**未证实且当前按“没有可用 seek”设计。** 角色 `SetAnimation` 支持 `SpeedMultiplier`（`Content/Scripts/EventPresentation.lua:2419`），UI 动画还使用过 `StartFrameFraction`（`Content/Scripts/HUDLogic.lua:1518-1546`）和 `SetAnimationFrameTarget`（`Content/Scripts/CombatPresentation.lua:78-82`）；但没有找到 Granny 模型按秒或按帧 seek 的原版用例，不能把 UI 能力直接外推到骨骼动画。

没有 seek 时，只在 `animInstance` 改变时调用一次 `SetAnimation`，之后让本地动画自由运行。20 Hz 快照下，片段切换检测量化误差上限约 50 ms，另加网络抖动；丢一帧约再加 50 ms。循环播放会保留这份相位差，时钟速率差还会累积。不能每帧重播片段，否则动画会卡在开头。探针须测“按权威 `animTime` seek”“按 `PlaySpeed` 短时追赶”“仅切换时重启”三种能力，再定最终策略。

## 2. 抑制本地模拟

### 2.1 进入同一房间

冷启动使用：

```text
/DirectLoad=F_Combat01 /DirectLoadShell=false /AllowSaveLoad=false /RequireFocusToUpdate=false
```

该组合已经在隔离目录实测且真实 `Profile*.sav` 哈希未变（`docs/blockers.md:9-11`）。运行中换到权威房间用 `LoadMap({ Name = roomName, LoadBackgroundColor = ... })`；原函数先挡输入、清非持久线程、调用 `LoadMapInternal`，并在加载前后各 yield（`Content/Scripts/Main.lua:547-569`）。原版换房也是传 `Name` 和可选 `ResetBinks`/背景色（`Content/Scripts/RoomLogic.lua:4417`）。

房间名相同还不够：应用快照前必须确认权威 `room.name` 与访客地图一致，并用本地 `SessionState.MapLoads`/权威房间实例号重建全部木偶，防止跨地图复用对象 ID。

### 2.2 要钩住的原版边界

`OnAnyLoad` 会自动调用 `StartRoom`（`Content/Scripts/RoomLogic.lua:180-236`），而 `StartRoom` 最终调用 `StartEncounter`（`Content/Scripts/RoomLogic.lua:1284-1339`）。仅让 `StartEncounter` 返回仍不够：`StartRoom` 随后可能标记 `AllEncountersCompleted`、尝试解锁出口，并执行 `PostCombatEvents`（同文件 `1318-1341`）。因此不能只在 `ApplySnapshot` 中删怪；隔离 stage 应在首次 `StartRoom` 前安装以下 guest-mode 门禁：

1. **`StartRoom` guest cutover：主门禁。** 保留地图、英雄和安全房间初始化，但在 encounter 尾段（原版 `RoomLogic.lua:1318` 附近）直接返回，不进入 `StartEncounter`、出口检查和 `PostCombatEvents`。首探针可在 stage 的物理副本里做这一处可审计改动；任意房间通用化前须逐段确定哪些前置 RoomEvents 也要拒绝。
2. **`StartEncounter`：第二道门禁。** guest mode 直接返回，不设置 `InProgress`、不运行 encounter events。原函数会标记进行中、运行事件、写完成统计并尝试解锁出口（`Content/Scripts/RoomLogic.lua:1848-1939`）。
3. **`SessionState.BlockSpawns=true`：兜底。** 原版 `HandleEnemySpawns` 在该标志为 true 时等待（`Content/Scripts/EncounterLogic.lua:458-462`），但它会令线程悬停，不能替代前两项。
4. **`SetupPreActivatedEnemies`：审计/抑制地图预置单位。** 它在 cutover 之前遍历延迟单位并 `SetupUnit`（`Content/Scripts/RoomLogic.lua:1127-1129,1635-1645`）。首探针应断言 F_Combat01 没有非木偶 `ActiveEnemies`；推广到任意房间时需包装此函数或在登记前按 guest mode 拒绝本地单位。
5. **`SpawnRoomReward`：guest mode 返回 nil。** 原函数会创建祝福或消耗品并登记必拾对象（`Content/Scripts/RewardLogic.lua:303-430`）。
6. **`UnlockRoomExits`：guest mode 返回。** 原函数会设置 `ExitsUnlocked`，并在通常路径调用 `RequestSave`（`Content/Scripts/RoomLogic.lua:3778-3838`）。
7. **`DamageHero`：guest mode 返回，并给本地英雄永久 invulnerability flag。** `SetPlayerInvulnerable` 最终调用引擎 `SetInvulnerable`（`Content/Scripts/CombatLogic.lua:1999-2008`）。`SessionState.BlockHeroDeath` 只能阻止死亡判定（`Content/Scripts/CombatLogic.lua:1423-1431`），不能代替阻止扣血。

包装只在明确的 guest stage/session 标志下生效，退出或热更新必须恢复原函数。正式实现还需统计每个被抑制函数的调用次数，任何非零 `StartEncounter` 原函数调用、奖励创建、出口解锁或 `RequestSave` 都是失败。

### 2.3 本地英雄

推荐把本地 `_PlayerUnit` **隐藏并冻结，只当输入采样候选；画面和镜头都使用本席木偶**：

- `SetAlpha(..., 0)`、关闭单位/弹体碰撞、`SetPlayerInvulnerable("H2TGuest")`。
- `FreezePlayerUnit` 会关闭 Use/Move/Rush/Attack 等控制并停止单位（`Content/Scripts/UILogic.lua:848-881`），可保证首探针无本地攻击。
- 当前 `play` 客户端先从 `ReadLocalInput` 取样，再发送输入（`src/client/play.lua:31-44`）。**未证实**：冻结后 `IsControlDown` 是否仍反映物理按键。若冻结使取样归零，正式版本须改用已有 `rom.inputs` 观察回调/原生采样器，在动作门禁之前取物理状态；不能为了采样让本地英雄产生攻击或移动。

首探针不测输入，只隐藏并冻结。输入采样与抑制兼容性应是下一支独立探针。

## 3. 镜头

每个访客在创建本席木偶后调用：

```text
LockCamera({ Id = ownPuppetId, Duration = 0, Retarget = true })
```

原版反复将 `LockCamera` 指向英雄，也接受由演出传入的任意目标 ID（`Content/Scripts/PresentationBiomeI.lua:1637-1641,2231`）；`PanCamera` 还能框多个 Thing（`Content/Scripts/EventPresentation.lua:1445-1456`）。因此“跟随一个真实 Thing”有源码依据；装饰 obstacle 是否可长期成为 lock target **未证实**，首探针必须边移动边观察。每次房间加载及原版 presentation 结束后需重新锁定，因为原版演出也会改镜头。

## 4. 弹体、特效、伤害数字、血条

首个可行性探针只要求房间、角色/敌人木偶、位置、朝向、核心动作和本席镜头。实际“最小可玩”还需要能读懂威胁，因此敌方弹体、攻击预警/命中特效和 HP 条应列为第二期；伤害数字可稍后，纯装饰特效可按优先级补。

原版现成接口如下：

- 特效：`CreateAnimation({ Name=..., DestinationId=... })` 可挂到 Thing；命中特效实例见 `Content/Scripts/CombatPresentation.lua:2248-2251`。
- 弹体：`CreateProjectileFromUnit` 可直接生成原版弹体（例如 `Content/Scripts/PresentationBiomeQ.lua:837-916`），但它是**玩法弹体**，可能碰撞和造成伤害，不是安全的显示接口。第二期应先找“仅视觉 projectile/obstacle”或把所有伤害、碰撞、on-death 属性逐项清零后单独验收。
- 伤害数字：`DisplayDamageText` 是原版入口（`Content/Scripts/CombatPresentation.lua:1302-1312`），简单文本可用 `InCombatText`（同文件 `1898-1918`）；前者依赖较完整的 victim/triggerArgs。
- 血条：`CreateHealthBar` 在目标 Thing 上生成并附着三个 UI obstacle，`UpdateHealthBar` 用 Health/MaxHealth 更新（`Content/Scripts/CombatPresentation.lua:18-82,264-284`）。木偶表可提供这些字段，但该函数会写全局 UI 状态，需做销毁和换房测试。

第二期快照还要增加 projectile/FX 的实例 ID、类型、出生 tick、位置/速度/角度、寿命和可见性，以及伤害事件的数值、目标与样式；不能仅靠角色动画猜弹体。

## 5. 快照需要补哪些字段

### 5.1 现状

`Messages.snapshot` 目前只包装 `tick/heroes/enemies/room`（`src/protocol/messages.lua:156-163`）。每个 actor 实际由 `ReadActors` 提供：

- `id/kind/x/y/hp/maxHp/alive/facing`；
- `kind` 已是 `GetName` 返回的单位名，不是模型资源名；
- HP 来自 Lua unit，存活、位置、朝向分别来自 `IsAlive`、`GetLocation`、`GetAngle`（`src/hack/game.lua:460-483`）；
- 敌人仅取 `EnemyTeam` 与 `ActiveEnemies` 交集（`src/hack/game.lua:551-579`）。

客户端按更大的 tick 接受完整快照，整份替换旧视图（`src/client/connection.lua:94-109`）。因此“快照中消失即销毁”已可表达基础生命周期，但不能表达死亡/出生演出或引擎 ID 复用。

### 5.2 建议增加

| 字段 | 用途 | 权威端候选来源 |
| --- | --- | --- |
| `entityEpoch` 或 `(roomInstance, spawnSerial)` | 防止同一原生 ID 复用时沿用旧木偶/动画 | 房间实例已有；spawn serial 需在 `ReadActors` 首次见到对象时分配。 |
| `unitName` | 用于 `SpawnUnit`；可直接把现有 `kind` 明确定义为此字段 | 已由 `GetName` 读取（`src/hack/game.lua:470-482`）。 |
| `model`、`texture/costume`、武器/附件集合 | 英雄外观、变体和 Boss 阶段 | `GetThingDataValue` 已能读 `Graphic`/`Scale`（`Content/Scripts/PresentationBiomeO.lua:31,799`）；`GrannyModel`/alpha 的通用读回未证实，必要时扩展固定版本原生只读器。 |
| `animClip`、`animTime`、`animDuration`、`animInstance`、`animLoop`、`animSpeed` | 不重复重启动画并校正相位 | 零售 Lua 只可靠读到 `Graphic`；精确片段、局部时间、总时长和实例槽位来自旧固定版本原生探针（`docs/blockers.md:22-23`），需把同一只读能力接进 `ReadActors`。 |
| `facing`（改为必需）、`scale` | 朝向和大型/缩小单位 | facing 已由 `GetAngle` 读取；scale 可由 `GetThingDataValue(...,"Scale")` 读取。 |
| `visible`/`alpha`、`drawGroup` | 隐身、退场、层级 | 原版有 `SetAlpha`，未找到对应 stock getter；用原生只读或在权威脚本包装可见性变更。 |
| `spawnedTick`、`despawnReason`（事件流） | 出生/死亡 FX、区分隐身与销毁 | 完整快照仍负责最终一致性；事件只做一次性演出。权威在对象首次/末次出现时产生。 |
| `action`/`phase` 与状态标签 | 片段不可直接映射时提供语义回退 | Lua unit 的 AI/武器状态或固定版本只读器；当前未实现。 |

第二期再加 projectile/FX/damage event。协议校验也要同步收紧；当前敌人只校验有数值 `id`（`src/client/connection.lua:94-96`），不足以安全驱动原生资源名。

### 5.3 大小与频率

按当前 codec 的实际编码格式（键名逐记录重复，`src/protocol/codec.lua:20-63`）估算：

- 4 英雄 + 20 敌人，现有字段约 **2.6 KiB/帧**；
- 加入上表第一期字段后约 **7.0 KiB/帧**；
- 4 英雄 + 30 敌人约 **9.9 KiB/帧**，仍低于单消息 64 KiB 限制（`src/protocol/codec.lua:6-7`）。

建议权威 **20 Hz** 发完整 actor 快照、访客 60 Hz 插值；典型约 140 KiB/s/访客，30 敌人约 200 KiB/s/访客，四访客合计约 0.55–0.8 MiB/s（不含 TCP/IP）。首版先保留完整快照的恢复性；若后续加入大量弹体，应让 actor 完整快照降到 10–20 Hz、弹体走带序号 delta/event，并考虑字典化资源名和压缩，不能继续逐弹体重复长键名。

## 6. 备选路线

**主机渲染后视频串流。** 优点是完全忠于权威画面，不需要复制动画状态；缺点是每位访客要求“以自己角色为中心”，主机必须额外渲染每个独立镜头，而当前只有一个游戏窗口/视图，且增加编码带宽与输入到画面的延迟。若原生木偶最终被资源或动画接口卡死，可考虑“每席额外 render pass + WebRTC”，但它不是低成本回退。

**复用 Ghost/Shade 系统。** Ghost 本身是 `SpawnObstacle` 后 `SetupObstacle`，再由 Lua `Move`/动画驱动（`Content/Scripts/GhostLogic.lua:35-91`；`Content/Scripts/HubPresentation.lua:4236-4261`）。它证明装饰世界对象可移动，但 Ghost 数据只提供 Shade 外观/表情，且 `BaseGhost` 仍继承可破坏物并有碰撞反应（`Content/Scripts/ObstacleData.lua:1692-1705`），不能直接呈现任意敌人和 Melinoë。可以借其生命周期写法，不能把它当通用角色复制系统。

**D3D/原生渲染层自绘。** 可避开战斗登记，但旧调查已证明无 Thing 的原版 `ModelAnimation` 资源初始化会解引用宿主（`docs/blockers.md:24-26`）。自己维护模型、骨骼、材质和深度排序会变成版本绑定的第二套渲染器。只有“真实 Thing 木偶也无法隔离”时才值得考虑；屏幕空间图标/简化 sprite 可作为诊断降级，不满足 D028 的原生动作目标。

## 7. 结论与第一个探针设计

### 7.1 推荐

推荐顺序是：**敌人 `SpawnUnit` 但不 `SetupUnit`；英雄用 `BlankObstacle + Melinoe_Mesh`；所有对象做碰撞/伤害/交互/组隔离；20 Hz 权威快照驱动，访客插值；本地 `StartEncounter` 等边界硬抑制。**

### 7.2 隔离 stage 探针

预录一段 10 秒、20 Hz、共 201 帧的权威轨迹，包含：

- Brawler：直线、停顿、转向，至少在录制所得 idle/move 片段间切换两次（已知移动片段为 `Enemy_Brawler_Move`，`docs/blockers.md:23`）；
- Melinoë：不同方向移动与停顿，至少 `Melinoe_Staff_Idle`/一个已验证移动片段切换；
- 每帧记录位置、角度、clip、clip time/length 和实例代号。

精确步骤：

1. 新建物理隔离 stage 包，以 `/DirectLoad=F_Combat01 /DirectLoadShell=false /AllowSaveLoad=false /RequireFocusToUpdate=false` 启动；不触碰真实存档目录。
2. 在房间 `StartRoom` 前启用 guest mode；在 `StartRoom` 的 encounter 尾段前 cutover，另包装 `StartEncounter`、`SetupPreActivatedEnemies`、`SpawnRoomReward`、`UnlockRoomExits`、`DamageHero` 并置 `SessionState.BlockSpawns=true`；每个包装记调用计数。
3. 隐藏、冻结、无敌化本地 `_PlayerUnit`，记录其初始 HP。
4. 生成一个 `Brawler` Thing，不调用 `SetupUnit`；移出玩法组，关闭两类碰撞、StopsProjectiles、交互并设无敌。断言其 ID 不在 `ActiveEnemies`、`RequiredKillEnemies`、`MapState.RoomRequiredObjects`。
5. 生成一个 `BlankObstacle`，设 `GrannyModel="Melinoe_Mesh"`，同样隔离；锁镜头到该英雄木偶。
6. 以录制 tick 回放 10 秒：每帧插值/Teleport/转向，只在动画实例改变时 SetAnimation；分别尝试并记录 seek/追赶能力。于 0、3、6、10 秒截图，并读回 Thing 位置、角度、Graphic；若原生动画读器可用，同时读回 clip/time。
7. 结束后销毁木偶，输出所有抑制计数、对象登记表、英雄 HP、奖励/出口状态、`RequestSave` 计数及测试前后存档哈希。

### 7.3 需要提供的 CLI/GUI

沿用 D024 的 stage 入口，建议接口为：

```powershell
.\tools\h2t.ps1 stage prepare guest-render-probe GuestRender F_Combat01
.\tools\h2t.ps1 stage start guest-render-probe
.\tools\h2t.ps1 stage status guest-render-probe
.\tools\h2t.ps1 stage env guest-render-probe replay trace-10s
.\tools\h2t.ps1 stage capture guest-render-probe 0,3,6,10
.\tools\h2t.ps1 stage stop guest-render-probe
```

`prepare` 返回隔离目录和 trace 哈希；`status` 返回 room/load、两个 puppet ID、当前帧、clip、位置误差、隔离登记和 PASS 子项；`replay` 是幂等的一次性请求并带 request ID；`capture` 保存截图和同 tick 状态。控制页“场景准备”增加同名 GuestRender preset、开始回放、截图、状态和停止按钮，调用同一 stage 后端，不另做游戏内 GUI。

### 7.4 PASS 如果

同时满足：

1. 两木偶在 10 秒内完成 201 帧；每个采样点读回位置与轨迹一致（允许不超过 1 个世界单位的数值误差），角度和可见移动方向一致。
2. 两者均显示正确原版模型；每个指定切换点后 1 个快照周期内进入目标动画，动画持续推进而不是每帧重启；截图能辨认移动、停顿和转向。
3. 镜头持续以英雄木偶为中心，无跳回隐藏本地英雄。
4. 原版 `StartEncounter` 主体调用 0 次；无非木偶 `ActiveEnemies`/`RequiredKillEnemies`，木偶也不在玩法登记中。
5. 本地英雄 HP 不变、未死亡；无伤害、弹体或命中回调。
6. 无奖励对象、无出口解锁；`SpawnRoomReward`、`UnlockRoomExits` 和 `RequestSave` 的原函数调用均为 0。
7. 私有 stage 与三个真实 `Profile*.sav` 的测试前后哈希不变，进程退出后无残留木偶资源错误。

## 8. 风险清单

| 风险 | 触发条件 | 在最早探针中暴露 |
| --- | --- | --- |
| `SpawnUnit` 即使不 setup 仍启动引擎 AI/攻击 | Brawler 自行移动、发弹体或选目标 | 先静置 2 秒不发轨迹；监控位置、弹体和 AI/组登记。 |
| 木偶仍参与碰撞或拦弹 | setters 不覆盖 Thing 初始数据/组碰撞 | 让隐藏英雄/测试 projectile 穿过木偶；检查碰撞回调为 0。首探针至少核对属性读回。 |
| 无敌仍产生命中副作用 | 攻击命中 invulnerable Thing 仍触发提示、击退或效果 | 静态安全探针通过后，单独发一个零伤害测试命中并检查回调；不在首轮混入。 |
| Brawler 数据默认进入遭遇/掉落 | 意外调用 `SetupUnit`/`Kill` | 每帧断言三张登记表无 ID，包装 `SetupUnit`/`Kill` 记录木偶调用。 |
| Melinoë obstacle 只有部分模型或缺武器/材质 | `Melinoe_Mesh` 需要玩家专属附件或 costume setup | 首帧近景截图，逐个播放 idle/move；第二探针再覆盖每种武器动作。 |
| 动画不能 seek，长时间明显漂移 | 只有按名重启；本地/权威时钟速率不同 | 10 秒同时记录权威与访客 clip time；报告最大/末尾相位差和循环边界。 |
| 动画名与木偶宿主不兼容 | 权威实际 clip 不在该模型资源链 | 每次 SetAnimation 后读 `Graphic`/原生 clip；失败立即记录资源名，不做猜测映射。 |
| 本地遭遇在 hook 前启动 | stage 模块装载晚于 `OnAnyLoad`/`StartRoom` | 状态必须证明 hook-installed tick 早于 StartRoom；否则 stage 私有脚本在加载边界安装。 |
| 预置敌人绕过 `StartEncounter` | `SetupPreActivatedEnemies` 在 StartRoom 前半段运行 | 冷启动即检查 `ActiveEnemies` 和 `EnemyTeam`；非空即失败并列出 ID/name。 |
| 冻结后无法采样输入 | `IsControlDown` 被 combat control block 屏蔽 | 下一独立探针对比冻结前后物理按住读数；必要时改用 `rom.inputs`/原生采样器。 |
| 镜头被原版演出或 clamp 抢回 | room presentation 调用 Pan/LockCamera | 全程记录 camera target；每次 map load/presentation 后重新锁，若频繁争抢则包装镜头演出。 |
| ID 跨房复用导致旧木偶串线 | 引擎回收后复用数值 ID | 每次 `SessionState.MapLoads` 变化先销毁本地映射，并用 `entityEpoch` 区分。 |
| 存档副作用 | 出口/奖励路径漏钩，或错误启动参数 | 统计 `RequestSave`，用 `/AllowSaveLoad=false`，并比对私有和真实存档哈希。 |
| 完整快照在大量敌人/弹体时超限 | 逐对象长键名、30+ 敌人及大量 projectile | 用录制的大房间离线编码；接近 64 KiB 前先字典化和拆 actor/projectile 通道。 |

最大的三个未证实点是：① 未经 `SetupUnit` 的 Brawler 是否在零售实机中既可完整渲染又绝对惰性；② 骨骼动画是否存在可用 seek，以及无 seek 时 10 秒相位误差；③ `BlankObstacle + Melinoe_Mesh` 是否能稳定播放完整英雄战斗片段、附件并作为持续镜头目标。

## 9. 快照 v2 与轨迹格式（lead 定稿，后续实现的固定接口）

权威到每个访客有两类消息，都走现有 `Codec` 和 TCP 分帧：

```lua
-- 完整状态，20 Hz。键名短，减少重复（见 §5.3）。
{ t = "snap2", v = 2, tick = 1234, time = 61.85,          -- time：权威游戏秒，插值用
  room = { name = "F_Combat01", inst = 7,                  -- inst：权威地图加载序号；变化即全部重建
           exits = false, combat = true },
  ack  = { [1] = 880, [2] = 412 },                         -- 每席最后一个已应用的输入 seq（§10 对账用）
  ents = {                                                 -- 当前可见的全部实体
    { k = "7:3", id = 40211, c = "hero", n = "_PlayerUnit", s = 2,   -- k：房间实例:首见序号；c：hero|unit|obj|proj
      x = 1520.0, y = 830.5, a = 270.0, vx = 0, vy = 0,
      hp = 30, mhp = 30, al = true, vis = 1.0, sc = 1.0 },
    { k = "7:9", id = 40388, c = "unit", n = "Brawler", x = 0, y = 0, a = 90, hp = 255, mhp = 255, al = true },
    { k = "7:12", id = 557401, c = "obj", n = "ExitDoor", st = "locked" },
  },
  hud = { [2] = { hp = 30, mhp = 30, mp = 60, mmp = 60 } },  -- 本席 HUD 所需字段，按席
}

-- 一次性事件，可靠有序，带产生它的 tick；访客在插值时间轴到达该 tick 时播放。
{ t = "ev2", v = 2, tick = 1235, list = {
    { k = "anim", e = "7:9", clip = "Enemy_Brawler_Attack", sp = 1.0 },
    { k = "fx",   e = "7:9", name = "BrawlerSwipeFx", g = "FX_Standing_Top" },     -- 或用 x/y 代替 e
    { k = "proj", p = "7:p41", n = "BrawlerShockwave", o = "7:9", x = 0, y = 0, a = 90, spd = 900, rng = 600 },
    { k = "pend", p = "7:p41" },
    { k = "dmg",  e = "7:3", amt = 12, crit = false },
    { k = "ui",   s = 2, kind = "boon", op = "7/1/1", opts = { "PoseidonWeaponBoon", "PoseidonSpecialBoon" } },
} }
```

- 实体键 `k` 由权威在本房间实例首次见到该对象时分配，访客按 `k` 而不是原生 `id` 维护木偶，防止 ID 复用串线。`room.inst` 变化时访客销毁全部木偶并重建。
- 访客对远端实体按 `time` 插值，渲染时间落后最新快照约 2 个周期；对本席英雄走 §10 预测。
- `anim` 事件来自权威端包装的 Lua 动画入口（复核第 4 点）。Lua 层看不到的片段，在探针量化覆盖率后再决定是否加原生读取字段 `an = { clip, t }`。
- 弹体按 `proj`/`pend` 事件生成和结束，访客端在木偶层沿 `a`、`spd` 外推，只做显示。
- 版本：`v = 2` 与现有 `snapshot` 并存，访客在 hello 里声明支持的版本；未声明的旧客户端继续收 v1。

**轨迹文件就是录下来的权威 → 单个访客字节流**：文件头一行 `H2T-TRACE 2 <seat> <起始 tick>`，之后逐条为现有 TCP 帧（长度前缀 + Codec 字节），外加每帧的接收时间戳（毫秒）。回放器按时间戳把这些帧喂进访客真实的连接处理路径，所以回放验证的就是线上路径。

## 10. 本席角色预测（D031：按公网设计）

不再隐藏冻结访客本地的 `_PlayerUnit`，而是让它成为本席角色的预测体：

1. **本地原版操作**：访客的物理输入照常驱动本地英雄。移动、冲刺、武器动作和自身弹体由本地原版引擎立即呈现，碰撞也用同一张地图，延迟为 0。同一份输入带 `seq` 发给权威（现有 `Messages.input` 已有 `seq`）。
2. **本地无战斗后果**：本地没有敌人（木偶不在 `EnemyTeam`、不拦弹、不可受击），本地英雄无敌，本地弹体打不中任何东西；guest 门禁（复核第 2 点）保证不发奖、不开门、不写档。HP 和魔力的显示以权威 `hud` 为准。
3. **对账**：访客记录每个 `seq` 发送时本地英雄的位置。快照带回 `ack[本席]` 和权威位置后，比较该 `seq` 时刻的本地位置。误差小于阈值时在约 100 ms 内平滑修正；超过阈值，或权威判定本席被击退、眩晕、拉拽、倒地、进入菜单时，直接瞬移到权威位置，必要时用 `FreezePlayerUnit` 暂停本地控制，直到权威恢复。
4. **装备同步**：本席武器、形态和祝福在进房和变化时由权威下发，访客以 guest 门禁保护的方式在本地英雄上复现，只为让本地动作预测和权威一致。首探针只用默认武器、不带祝福。
5. **他席英雄**：仍用 `BlankObstacle + Melinoe_Mesh` 木偶，按快照插值，动作按 `anim` 事件播放。

探针要量化：在本机双实例上人为注入 0 / 50 / 100 / 150 ms 往返延迟，执行一段固定的 30 秒输入脚本，记录本地预测位置和权威位置的误差分布、修正次数和瞬移次数。

这条路线同时绕开了 §2.3 的“冻结后 `IsControlDown` 是否还能采样”问题，因为本地英雄本来就不冻结。新增风险：本地英雄的武器动作会触发本地 Lua 事件（例如命中回调、魔力消耗），必须确认 guest 门禁下这些都只影响本地显示。
