# 房间通行与原版奖励

房间与奖励的离线验证在 `python tests/all.py`：`tests/reward_cli.lua`（任意神祇的 reward list/take/choose）、`tests/read_actors.lua`（房间投影、出口、奖励与每席认领）、`tests/seat_hero.lua`（访客席原版抽取与授予）。旧的五进程 `--stock-room` 夹具随假世界删除（D060-1）。

## 已确认的原版入口

以下行号来自本机 Steam v1.143476 的 `Content/Scripts`。它们是源码证据，室内交互和多人授予仍需运行验证。

| 观察阶段 | 原版脚本 |
| --- | --- |
| 遭遇结束 | `RoomLogic.lua:1897–1939` 在开始时将遭遇加入 `ActiveEncounters`，执行该遭遇的事件后才移除并设置 `Completed`。`EncounterSets.lua:452` 等场景在事件中生成房间奖励；`EncounterData_Opening.lua:28` 也有战斗前奖励。敌人死亡、奖励出现和遭遇结束是独立观察。 |
| 房间奖励 | `RewardLogic.lua:34–59, 210–258, 303–457` 用原版重复限制、房间和游戏状态条件选择内容，再按房间、遭遇及行为配置生成实际奖励。房门的预览和 `ChosenRewardType` 是配置或预告，实际机会以生成的原版对象为准。房间必需对象表也会包含其他交互。 |
| 拾取、选项、消耗 | `InteractLogic.lua:303–354` 从原版使用事件取得对象和玩家，检查使用要求。其 `UseLoot`（621–691）还检查阻挡敌人、界面及价格；返回成功值并不足以证明授予。`HandleLootPickup`（693–739）将对象设为不可用并打开原版选择界面。`UpgradeChoiceLogic.lua:940–1066` 由实际按钮执行原版选择，效果进入当前英雄，必要对象随后移除。普通消耗品走 `UseConsumableItem`（`InteractLogic.lua:979`）。 |
| 解锁及用门 | `RoomLogic.lua:3100–3131` 检查死亡、必需对象、阻塞界面及未结束遭遇。`UnlockRoomExits`（3778–3845）先标记房间，延时后 `DoUnlockRoomExits`（4002–4010）才把具体门设为可用。`ObstacleData.lua:251–254` 将门的使用事件交给 `AttemptUseDoor`（`RoomLogic.lua:749–875`），门本身还检查 `InUse`、特殊要求和额外遭遇。`LeaveRoom`（4159–4162、4360–4417）标记离开并走原版切图。 |

`CurrentRun.CurrentRoom` 在实际 `LoadMap` 之前已经赋值。发布下一房状态时，需要等待进图生命周期和对应 `MapState` 一致，再读取角色与交互对象。直接调用门或奖励脚本会跳过部分原版正常交互流程。以上函数只作为观察位置和验证原版路径的依据。

## 权威快照

`Server.listen(socket, port, engine, { stockRules = true })` 选择原版观察路径。权威转交已经入席的玩家输入，再用一次 `Engine.ReadActors()` 读取角色和可选的 `room`，作为同一 tick 的完整快照。这个路径没有旧的缩放、击杀授奖或死亡命令。现有不带 `stockRules` 的 Fake 测试继续验证旧版命令和传输。

- `room.id` 是本次权威会话中递增的进图实例编号，并随会话保持。重复地图名、返回同一地图和对象 ID 重用都可以产生新实例。`name` 只是地图名。缺少一致的进图状态时省略 `room`。
- `room.encounter` 是可选的当前原版遭遇记录，带房间内的实例 `id`、`name` 和 `completed`。多个同名遭遇需要不同实例 ID；角色消失或怪物血量为零不决定完成状态。
- `room.leaving`、`room.exitsUnlocked` 和可选 `room.exits` 分别投影离开、房间解锁及原版提供的门。门记录带原版对象 `id`、`readyToUse`、`inUse` 和可选的已知 `destination`。客户端提示仍以权威状态为准，使用动作走原版检查。
- `room.participants` 是可选的已验证席位数组，含仍保留资格的断线席位。参与资格由权威在相应原版奖励机会出现时确认。重连继承原席位；新连接或晚加入不能靠请求获得旧机会。
- `room.rewards` 是可选的当前房间奖励记录数组。每条记录带房间内唯一的逻辑机会 `id`、所属 `encounterId`、`kind` 和可选的原版 `objectId`。后者是当前物件的引用。已消耗机会可在当前房间内继续携带凭据，即使物件消失。
- 每个机会的可选 `claims` 数组每席至多一条，带 `playerId` 和 `state`（`eligible`、`claiming` 或 `consumed`），已消费时可带观测到的 `choice`。消耗只在原版提交确认后记录，且同一机会同一席只提交一次。缺少 `participants`、`rewards` 或 `claims` 表示尚未得到对应观察，空数组表示已观察到该集合为空。
- 客户端从全量快照恢复当前视图，并丢弃较旧的 tick 和回退的房间实例。换房即替换旧房的敌人、门和奖励视图，也能从下一房的一份快照加入。房间、门、奖励和领取状态没有独立的客户端写入入口。

## 实机只读投影

`Game:ReadActors()` 在原版 `OnAnyLoad` 通知的名称、房间表、`SessionState.MapLoads` 及 `SessionMapState` 一致，且原版已完成延后物件初始化时附带房间数据。对应原版顺序见 `RoomLogic.lua:126–175, 180–236, 295–359`。装载确认前省略房间作用域。同一地图的不同进图使用不同编号；同一进图中的主遭遇以原版遭遇表保持身份。Lua 热更新沿用同一游戏实例及已登记的加载回调。门来自 `MapState.OfferedExitDoors`，通过原版 `IdExists` 核对对象；读取不到门时省略 `exits`。

关闭覆盖层且禁用存档的 `F_Combat01` 实机验证中，四个 localhost 观察端（只读观察模式，已在 D060-1 删除）收到同一份房间、`FIntroFight` 和锁定的原版门 `560570`，热更新和重连后房间及遭遇编号不变。该次遭遇仍在进行。真实关卡完成、可用门的使用及原版奖励领取仍需验证。同名地图重访、装载窗口及不同遭遇的编号由 `texlua tests/read_actors.lua` 的夹具覆盖，只读传输用 `texlua tests/observer.lua` 检查。运行实机观察端见 [观察模式](network.md#实机只读观察模式)。

### 已生成的原版奖励

已打包的 `F_Reprieve01` 使用 `HealthRestore`。其房间开始事件调用原版 `SpawnRoomReward`，两次实机只读探针在固定生成点 `40055` 分别观察到原版 `PoseidonUpgrade` 和 `MaxHealthDrop`。来源见 `RoomDataF.lua:2960–2974`、`EncounterData_Unique.lua:4–12`、`RoomLogic.lua:1198, 2275–2283`、`RewardLogic.lua:399–428` 及 `InteractLogic.lua:861–865`。

当前投影仅包含 `HealthRestore` 的原版指定点上已确认可用的物件。它使用生成点的 `RewardPointsUsed` 记录定位 `RoomRequiredObjects` 中的对象，确认原版 `LootObjects` 或无购买要求的 `ActiveObstacles` 条目引用同一对象，再核对原版 `IdExists`、`IsUseable` 和 `GetName`。商店也会写 `RewardPointsUsed`，其配置见 `StoreLogic.lua:647–668`。门前预告、商店标记和未验证类型不会形成奖励记录。奖励的逻辑 ID 绑定于该进图中的原版对象表。原版在奖励已经出现时可能尚未写入 `Completed`，此时允许先送带 `encounterId` 的奖励，确认结算状态后同一 ID 会出现在遭遇记录上。

停止展示奖励可能是物件关掉了使用、准备选择或消失。原版选择界面的 `CurrentLootData` 和 `ScreenAnchors.ChoiceScreen.Source` 只能提供上下文，实际选择的原版提交另有路径。观察模式省略未验证的奖励集合、玩家资格和领取凭据。

### 原版提交边界（源码）

- **祝福。** `InteractLogic.lua:303–354, 621–739` 的 `OnUsed` 给出源物件 `TriggeredByTable` 和交互者 `UserTable`。有些使用记录在检查前就写入。拾取将物件禁用并打开选择，之后原版界面才根据输入可用性和实际按钮调用选择函数（`UILogic.lua:910–931`、`UpgradeChoiceLogic.lua:501`）。`HandleUpgradeChoiceSelection`（940–1066）在处理前先设置 `ChoiceMade`，再将实际选择加入 `CurrentRun.Hero`，叠层时修改已有特质。普通祝福的实质结果是 `AddTraitToHero` 转入 `AddTraitData`，后者在实际角色的 `Traits` 中插入带 ID 的原版实例（`TraitLogic.lua:471–493, 873–912`）。原版升级替换与额外祝福可在一次选择流程里产生多个变化；应按同一原版选择流程核对最终结果。全局的 `LastUpgradeChoice` 也由其他事件写入，`LootChoiceHistory` 仅保留深度、奖励名与选择内容。
- **免费消耗品。** `UseConsumableItem` 保留源物件和交互者入参，在检查死亡处理、使用限制、资源与阻止交互的敌人后才进入执行。禁用物件与演出先于效果；免费的原版分支跳过购买记账（`InteractLogic.lua:979–1037`）。已观察的 `MaxHealthDrop` 调用 `AddMaxHealth(amount, source, args)`，此处 `source` 是原物件，实际增益通过 `AddTraitToHero` 落到 `CurrentRun.Hero`，可能延后执行（`InteractLogic.lua:1055–1057`、`RoomLogic.lua:2722–2739`）。针对这类物件可核对该角色新增的 `RoomRewardMaxHealthTrait` 实例及其 `MaxHealth` 属性变化（`TraitData.lua:1302–1327`）。其他消耗品可能改全局资源，或用 `user.ObjectId` 应用效果（`InteractLogic.lua:1088–1105`、`ResourceLogic.lua:7–28`），受益人的判定需按实际效果入口验证。
- **区分状态变化。** 重复奖励可能重新启用物件（`InteractLogic.lua:1118–1129`），金币转换也可清除必需物件并销毁目标（`GiftLogic.lua:90–114`），换房重新初始化地图对象与菜单上下文（`RoomLogic.lua:131–141, 184–193, 4360–4417`）。因此领取核对需同时关联原房间实例、原物件、交互者和实际受益角色；跨房时关闭尚无提交证据的旧机会，已确认的回执可按旧身份保留。门解锁、对象消失、血量变化和历史计数各自均缺少这条关联。

现有只读表可以核对同一房间里的角色特质和菜单来源。源码审计未发现同时暴露原物件、交互者及已提交效果的原版只读回执。后续在原生输入映射可用时，用固定输入表的 `Use` 走普通世界交互，用验证过的原版菜单 `Select` 选择并核对实际角色实例变化；免费消耗品只走普通 `Use`。在同一房间分别采样使用前、菜单打开或效果提交后的状态，再独立验证取消、对象失效及换房。当前未运行这些交互。

### 普通波塞冬祝福的领取回执

权威层 `gameplay/boon.lua` 按一次房间奖励机会分别保存每个席位的角色、有效选项、待确认选择和实际领取结果。引擎适配层调用 `setOptions` 提供经核实的选项；`select` 校验名册、角色和该席的选项；`confirm` 需要同一机会的选择凭据、实际受益角色、特质名和实例 ID。每席对同一机会最多确认一次。原版菜单表和按钮只在 `hack/stock_boon.lua` 转换为这些数据。菜单重建不会复制或提交一次选择。

当前房间的权威调用入口是 `Game:SelectBoon(roomId, rewardId, seat, choice)`。调用者从已认证的会话取得席号，入口用已绑定角色和原物件校验意图。已有有效选项时，调用无需菜单对象。快照 `room.rewards[].claims[]` 的 `options` 是该席已知的有效选项，`selected` 表示尚待引擎确认，`consumed/choice` 保留给已经落到受益角色的结果。访客可经 play 协议提交当前 `grantOptions` 中的一项，详见 [远端输入接口](network.md#正式插件的远端输入)。

宿主先领取普通波塞冬祝福时，权威端从原版新增特质取得宿主回执。随后即使物件移除，最初已绑定的访客仍可在同房、同遭遇使用该机会原有的轮次与选项。晚加入的席位没有这次机会；换房后旧机会关闭。若物件消失时没有已确认的宿主回执，系统不会据此延续机会。`tests/reward_cli.lua` 中宿主先领、访客随后领取即这一顺序。

**普通候选可以在开菜单前读取。** 安装版 `CreateLoot` 调用 `SetTraitsOnLoot`，后者根据当前英雄生成 `loot.UpgradeOptions`；房间还可能用指定选项替换这张表。适配层读取当房已识别物件的最终列表，调用原版 `CalcNumLootChoices(loot)` 取得该英雄的可选数量。数量覆盖全部候选时即可向已绑定的宿主席公布普通新增特质。读取快照和提交选择均不重新抽取。见 `RoomLogic.lua:2266`、`RewardLogic.lua:376`、`TraitLogic.lua:1746–1754, 1760–2001`。

数量小于候选总数时，具体封锁索引由 `CreateBoonLootButtons` 随机抽取，再应用到排序后的条目。`CreateUpgradeChoiceButton` 逐条写入 `item.Blocked`，原版领取历史也读取此字段。适配层核对当次抽取留下的全部索引（可能有空洞）及对应条目标记，之后同一张候选表可脱离菜单使用。限制尚未确定或重掷后等待新结果时，快照暂缺该席的待选记录，旧选择凭据失效；已经确认的领取记录保留。候选生成与数量限制均依赖当前英雄，访客仍缺少按其 Unit 生成原版候选的入口。见 `UpgradeChoiceLogic.lua:149–193, 441–445, 707–717, 1184–1199` 和 `UtilityLogic.lua:1094–1120`。

运行 `texlua tests/run.lua` 可重放无 UI 的双席交错选择和逆序确认。该用例显式提供两个受益角色的结果数据，用于验证逐席归属；真实访客能否获得效果仍见下文安装版脚本的限制。

权威插件在 `HealthRestore` 房间先观察到指定点的可用 `PoseidonUpgrade`。该物件成为原版选择屏的来源后，观察器核对实际选择屏、按钮引用的原物件、传给 `AddTraitData` 的同一份特质数据，以及该调用的受益角色。原版普通新增分支见 `UpgradeChoiceLogic.lua:940–974`，受益角色与新特质实例的插入和返回见 `TraitLogic.lua:471–493, 873–905, 1154`。插件原样转发调用；只有返回的带 ID 新实例存在于该角色的 `Traits`，且房间、机会和席位仍匹配时才记录一次。

（P3 起不再有原版祝福菜单路径：每席都领自己的份额，见下文“席位语义”。本段描述的观察器已删除。）领取记录不标识按键的玩家。换装、叠层、消耗品以及访客受益仍缺对应的提交观察。取消选择、打开界面和物件销毁都不会生成回执。已确认的 `claims` 随当房快照保留，换房后清除。权威控制页和读取该快照的客户端在“游戏回执”显示 `seat`、`state=consumed` 和原版特质名 `choice`。

从仓库根目录运行 `texlua tests/read_actors.lua` 可重放这一接口。提供本机游戏的脚本目录作为参数（`texlua tests/read_actors.lua "<游戏目录>/Content/Scripts"`），正例将执行该版本原版的选择、授予及特质插入函数，界面与引擎调用仍由夹具提供。归档实机已确认该房能出现波塞冬奖励；领取与席位投影在本次接口回放中验证。

### 访客席的祝福：原版抽取与授予（D047 P2）

原版选择与授予都以 `CurrentRun.Hero` 为受益英雄：`SetTraitsOnLoot` 的优先项、占槽、已有特质、数量上限、稀有度加成，`CalcNumLootChoices` 的限选，`CreateUpgradeChoiceButton` 的特质加工，`HandleUpgradeChoiceSelection → AddTraitToHero → AddTraitData` 的插入、缓存重建与属性变更，都读写当前英雄（`TraitLogic.lua:471–600, 873–1154, 1746–2001`，`UpgradeChoiceLogic.lua:141–196, 940–970`）。早先的适配层因此在 `hack/guest_boon.lua` 手写了一份抽取、在 `hack/stock_boon.lua` 手写了特质插入与按玩家的持有表。P2 按 D050 删除了这些手写部分：访客席的英雄表是一个完整的原版英雄（`docs/seat-context.md` §9），抽取与授予直接调用原版函数，运行时 `CurrentRun.Hero` 就是该席的英雄表（席位上下文的同步作用域 `SeatContext.scoped`）。

- **抽取**（`GuestBoon.roll`）：按 `CreateLoot`（`RoomLogic.lua:2240`）从 `LootData[物件名]` 复制一份该席自己的掉落表，带上物件的实例字段（`StackNum`、`ExchangeOnlyFromLootName`、`IgnoreRoomRarityBonus`、`BoughtFromShop`），在该席上下文里调用原版 `SetTraitsOnLoot`；再按 `CreateBoonLootButtons` 用原版 `CalcNumLootChoices` 与 `RemoveRandomValue` 封锁多余的行，按 `CreateUpgradeChoiceButton` 用原版 `GetProcessedTraitData` 等为每个可选行加工特质数据。重掷走 `RerollBoonLoot` 的同一调用（`BoonRaritiesOverride`、`ExclusionNames`）。换装项（`TraitToReplace`）、首局固定表（`ForceLootTableFirstRun`）、限选等都由原版按该席的特质决定。
- **每人一份独立随机（D001/D025）**：抽取期间原版的世界随机数（`GetGlobalRng`）换成该席自己的随机流，种子由权威实例种子、房间、机会、席号和轮次派生；同一机会、同一席总得到同一结果，不消耗也不影响世界随机序列。舞台场景沿用场景种子。
- **授予**（`GuestBoon.grant`，由 `Stock.grantGuest` 在回执协议内调用）：`HandleUpgradeChoiceSelection` 的英雄部分——换装项先 `RemoveWeaponTrait`，然后 `AddTraitToHero({ TraitData, FromLoot = true, PreProcessedForDisplay })`，再 `CheckNewTraitManaReserveShrineUpgrade`。实例 ID 预设为回执 ID `h2t/<房间>/<机会>/<席>/<Unit>`（原版 `AddTraitData` 保留预设的 `Id`；`GetTraitUniqueId` 在同一帧内可能在两席间重复）。回执确认失败时，用原版 `RemoveTraitData` 在同一上下文里撤回。授予时带 `SkipAddToHUD`/`SkipNewTraitHighlight`：权威窗口的 HUD 属于本窗口席位（D 类，P3 守卫）。
- **每席不做的部分**（世界或菜单的部分）：禁选神殿的 `BannedTraits`、`LogUpgradeChoice`、`CurrentRun.PickedTraits`、图鉴解锁、双倍祝福/双倍奖励、菜单演出。世界部分（`RoomRequiredObjects`、`LastReward`、`GameState.LootPickups`、出口解锁）由第一次领取做一次（P3，见“席位语义”）。原版 `AddTraitToHero`/`AddTraitData` 自身写 `GameState.LastPickedTraitName`、`GameState.TraitsTaken`（首席存档的发现记录），访客授予同样会写（P3 的 C 类守卫一并处理）。

协议层不变：`Game:SelectBoon` 返回选择凭据与该行 `{ Type, ItemName, Rarity }`；`Game:GrantSeatBoon(roomId, rewardId, seat, selection)`（`Stock.grantSeat`） 成功返回实例 ID，失败返回 `nil, reason`；同一机会每席只确认一次，重提成功凭据返回原 ID。

### 同一 run 内的访客持有状态

访客席的英雄表随 run 保存（`SeatContext.createSeatHero`，按名册席位的 slot 表索引）：原版 `CurrentRun.Hero` 在整个 run 内是同一张表、每房只换绑新单位，访客席同样如此。换房、离线持席、同房重连都复用这张表，祝福、HP、魔力、武器随之保留；每房绑定后，原版每英雄初始化在该席上下文里重做一次（属性变更重新作用到新单位）。D026：在离开的房间倒下的席位，下一房以 1 HP 回到同一张表。原版 `StartNewRun` 创建新 run 时，访客席从新表开始。dual/trio 的检查点（`tools/dual/reset.lua`）随 `CurrentRun` 一起复制各席英雄表，`reset <检查点>` 后访客的持有与 HP 一并恢复。

离线验证：`tests/seat_hero.lua`（原版抽取用私有随机流、授予后的字典/缓存/伤害修正、首席不受影响、换房保留与效果、D026、新 run）；`tests/reward_cli.lua`（reward CLI 端到端：重连保留该席份额、未绑定拒绝、回执失败经原版撤回、重试同一 ID、宿主先领后访客仍可领）；`tests/dual_reset.lua`（检查点携带席位英雄表）。

### 访客普攻与特攻祝福的命中来源

权威端沿原版 `DamageEnemy → CheckOnDamagedPowers` 处理直接命中。适配器核对 `AttackerTable`、`AttackerId` 和当前房间的原生席位绑定，依次读取攻击者自己持有的 `PoseidonWeaponBoon`（Melee）和 `PoseidonSpecialBoon`（Secondary）。每个实例的 `OnEnemyDamagedAction` 提供其武器、弹体条件和加工后的效果参数。离线期间已发出的攻击仍按角色归属处理。宿主与其法术召唤物沿用原版派发。

访客调用安装版 Lua 函数 `CheckPoseidonSplash` 的独立副本。该函数只捕获 `_ENV`；副本从实际访客 Unit 读取来源和特质，用逐席键调用原版冷却与多段命中计数。原版函数决定是否调用 `CreateProjectileFromUnit` 以及传入的目的地、倍率和角度。若安装的函数含有其他闭包依赖，插件保留原版派发并记录错误。

运行 `texlua tests/stock_guest_splash.lua "<游戏目录>/Content/Scripts"` 可重放效果接口。双持 Rare 的同一访客分别用 `WeaponStaffSwing` 和 `WeaponStaffBall` 命中同一目标，各进入一次溅射派发，各产生一次创建请求，倍率为 1.25 和 1.50。原生角色绑定与弹体创建端点由夹具提供。

Hell2Modding 1.0.125 将游戏全局表暴露为 `rom.game`，并向插件提供调试库。其 `sandbox_lua_state` 限制列表未包含这里使用的 `debug.getupvalue`、`string.dump` 或 `load`。LuaENVY 1.2.1 的模块导入使用文本模式；溅射适配器直接调用 Lua 的 `load(..., "b", env)` 装入同一 VM 生成的函数。独立 Lua 5.2.4 已重放该调用；游戏进程中的插件环境和实际弹体仍待实机验证。若正在运行已注册普攻回调的 `5f63be1`，更新后需重启宿主一次，以替换其中固化的普攻特质检查。

### 访客祝福的伤害倍率（席位作用域）

原版 `AddTraitData(unit, ...)` 把特质的 `AddOutgoingDamageModifiers`/`AddIncomingDamageModifiers` 放在该 Unit 自己的表上（`TraitLogic.lua:958–990`）。只看数据的条目（如 `ValidWeaponMultiplier`）对访客本来就按其 Unit 计算；依赖 `attacker/victim == CurrentRun.Hero`、`HeroHasTrait` 或 `GetTotalHeroTraitValue` 的条目以前对访客不成立。权威端的席位作用域（`hack/seat_scope.lua`，见 `tests/stock_seat_damage.lua`）让原版 `CalculateDamageMultipliers` 在访客席参与的命中里以该席英雄为 `CurrentRun.Hero`，这些条目从此读该席自己的特质。`CalculateDamageMultipliers` 之外的祝福效果（`OnEnemyDamagedAction`、暴击/幸运、武器属性改写、法力、受击分支）仍只认主英雄，另立任务；上文“不得切换当前英雄”指奖励授予与选择，席位作用域只在一次同步的倍率计算内切换并无条件恢复。

## 十字路口命运清单

原版清单按解锁、完成资格和已领取状态生成按钮。已解锁但未完成的项目没有领取动作。已领取项目只可能保留原版过场回放按钮。权威状态查询无需打开清单，直接读取 `GameState.QuestStatus`，缺项显示为 `Locked`。有 `SetupEvents` 的项目由原版清单决定当前显示名称和资格。查询在看到对应的原版领取按钮并核对当下条件后才报告可领取；清单关闭时仍可查询原版状态。适配器支持 `QuestOrderData` 中带固定正整数资源奖励的项目，包括 Moros 的 `GiftPoints × 1`。

权威在执行原版 `CashOutQuest` 前保存当时的名册，包括断线仍保留的席位。原版 `AddResource` 增加宿主钱包、累计取得量和本轮取得量。适配器核对同一调用的实际增量，再由原版 `CashedOut` 状态确认这次领取。确认后的访客余额和席位回执随宿主 `GameState` 保存。主英雄对应的席位读取原版钱包并显示 `stock-credited`，访客实际到账后显示 `credited`。晚加入的名字没有旧的领取回执。只存在原版 `CashedOut` 的旧存档继续显示已领取。原版故事重置明确重开的预言以 `StoryResetCount` 区分每次领取。

普通联机玩家可在已装载的 `Hub_Main` 领取共享预言。玩家连接提供席位，权威核对当前房间实例、该席仍存活的角色，以及角色是否在原版清单的交互距离内。权威打开原版清单，并在提交实际按钮前再次核对连接、角色、清单和资格。由这次操作打开的清单在可正常关闭时经原版关闭按钮退出。宿主可以照常操作自己打开的清单。

可信的场景控制可调用 `Game:CashOutQuest(questName)`，无需事先走到清单旁。该操作限于禁用存档的 `Hub_Main` 或 `QuestUnlockMoros` 场景。联机领取和场景操作都向原版输入等待器提交同一个实际按钮 ID。请求编号表示已排队；调用 `Game:QuestCashOutStatus(questName)` 查看原版 `status`、本次处理状态 `state`、各保留席位的 `receipts` 和当前 `balances`。玩家从权威的 `room.quests` 读取共享预言状态，只收到自己席位的回执和 `room.questBalances`。`screenEligibility` 表示该项可以提交给清单核验，实际领取仍须有对应按钮。CLI 玩家可用 `status` 查看。

原版源码位置为 `QuestLogLogic.lua:1–118, 154–223, 586–627`、`ResourceLogic.lua:7–59`、`QuestPresentation.lua:349`、`UILogic.lua:883–932`、`StoryResetLogic.lua:110–114, 190–191` 及 `SaveLogic.lua:1–4, 224–241`。

## 奖励 CLI：任意神祇的拾取与祝福选择（D037）

所有奖励操作从 CLI 发起，不经游戏 GUI、不模拟按键；控制页“奖励”面板（`POST /api/reward?op=list|take|choose&seat=<n>&arg=<id|选项>`）调用同一后端 `hack/stock_reward.lua`。

```powershell
.\tools\h2t.ps1 reward list 1                     # 当前房间该席可拾取的奖励（id、类型、名字）、已打开菜单的选项（名、稀有度）、该席持有的祝福
.\tools\h2t.ps1 reward take 1 2000128             # 以该席英雄为拾取者执行原版拾取
.\tools\h2t.ps1 reward choose 1 ApolloWeaponBoon  # 以该席身份按下原版菜单按钮，走完原版授予、关菜单、出口解锁
```

命令写入控制队列时带一个 `req=<令牌>`，CLI 等待游戏在 `status.txt` 写出带同一令牌的 `OK`/`ERR` 回复（含缩进的明细行）后打印并以退出码返回（`ERR` 为 1）。需要本机轮询权威（`control=polling`）。同机双实例时把 `USERPROFILE` 指向权威实例的 `profile` 目录再调用。

**原版调用链**（Steam v1.143476 `Content/Scripts`）：

| 步骤 | 原版函数 |
| --- | --- |
| 拾取 | 引擎使用事件 → `OnUsed` 处理器（`InteractLogic.lua:303–353`：`RecordUse`、`OnUseEvents`、`OnUsedGameStateRequirements`、`CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user)`）。祝福、锤子、石榴等 `LootData` 的 `OnUsedFunctionName = "UseLoot"`（`LootData.lua:23`） |
| 打开菜单 | `UseLoot`（`InteractLogic.lua:621`）→ `HandleLootPickup`（693：`UseableOff`、`CurrentLootData`）→ `OpenUpgradeChoiceMenu`（`UpgradeChoiceLogic.lua:2`：`ScreenAnchors.ChoiceScreen`、`CreateBoonLootButtons` 113）→ `HandleScreenInput`（`UILogic.lua:883`，等待 `ScreenInput<screen.Name>`） |
| 选择 | 按钮 `OnPressedFunctionName = "HandleUpgradeChoiceSelection"`（`UpgradeChoiceLogic.lua:499`）；`HandleScreenInput` 从 `NotifyResultsTable` 取被按组件，检查 `IsInputAllowed`/`IsUseable` 后调用 `HandleUpgradeChoiceSelection`（940）→ `AddTraitToHero`（`TraitLogic.lua:471`）→ `MapState.RoomRequiredObjects[source] = nil` → `CloseUpgradeChoiceScreen`（1073）→ `CheckRoomExitsReady`（`RoomLogic.lua:3100`）→ `UnlockRoomExits`（3778）→ `DoUnlockRoomExits`（3871） |
| 非祝福奖励 | 房间消耗品（`MaxHealthDrop`、资源、金币等）由 `SpawnRoomReward`（`RewardLogic.lua:303`）经 `CreateConsumableItem` 生成，`IgnorePurchase = true`；`OnUsedFunctionName = "UseConsumableItem"`（`InteractLogic.lua:872`）。`UseConsumableItem`（979）对 `CurrentRun.Hero` 生效（如 `AddMaxHealth` → `RoomRewardMaxHealthTrait`，`RoomLogic.lua:2722`），清除必需对象并 `Destroy`，再 `CheckRoomExitsReady` → `UnlockRoomExits`（1147–1150） |

`reward take`（与 `use`，`Game:SeatUse`）在原版 `thread` 协程里执行与 `OnUsed` 处理器相同的序列，最终调用对象自己的 `OnUsedFunctionName`；不检查距离（引擎在发出使用事件前检查），其余检查（阻挡敌人、界面、价格）由原版函数自己做。`reward choose` 把按钮组件 ID 交给正在等待的原版 `HandleScreenInput`（与 `GiftLogic`、`CloseUpgradeChoiceScreen` 投递菜单事件的方式相同），之后的授予、关菜单与出口解锁全部是原版代码。已跟踪的祝福机会经 `Game:ClaimBoon` 记录该席回执；锤子、石榴等未跟踪的菜单直接按同一按钮。旧的 `boon <seat> <room/reward/round> <option>` 是同一后端（`Game:ClaimBoon`）的带作用域写法，已标为过时。

**席位语义（P3，D049：没有首席）**：每个席位一样。原版掉落的祝福物件是一次机会；名册里每一席（包括原版玩家单位那一席）各有一份，在该席上下文里用原版 `SetTraitsOnLoot` 独立抽取（`hack/guest_boon.lua`，任意 `GodLoot`），某席第一次问到时才抽（之后入席的席位也有自己的一份）。`reward take <席> <id>`、该席的 `Use`、对该物件的原版 `UseLoot` 都打开该席自己那份；权威不打开原版祝福菜单（访客窗口的选择界面归 guestui，现在用 CLI `reward choose`）。`reward choose` 经 `Game:ClaimBoon` 用原版 `AddTraitToHero` 授予到该席的英雄表。**任一席第一次领取**时做原版选择的世界部分一次（`RoomRequiredObjects` 清除、`LastReward`、`GameState.LootPickups`，然后原版 `CheckRoomExitsReady` → `UnlockRoomExits`），谁都不用等别人；物件**保留到所有在线席都领完**再按 `DestroyOnPickup` 移除（或随离房消失）。每席每份机会只确认一次，再领读回 `ERR ... already-taken choice=<名>`。锤子与石榴和祝福是同一份额（D062、D078，`docs/seat-context.md` §13.3）：该席上下文里原版抽取、`reward choose` 原版授予（石榴为 `IncreaseTraitLevel`），服务器不开原版选择界面；房间消耗品也是每席一份：`take`/`use` 让原版 `UseConsumableItem` 在该席上下文里运行，非最后一席在不可见替身上执行，物件留到所有在线席都领完。首跑（`RunHistory` 为空）的 `F_Combat01` 带固定奖励表 `ForceLootTableFirstRun = { ApolloWeaponBoon, ApolloSprintBoon, ApolloManaBoon }` 和 `ForceCommonLootFirstRun`（`RoomDataF.lua:1296–1298`）：原版 `SetTraitsOnLoot`（`TraitLogic.lua:1794–1806`）用它代替 `PriorityUpgrades` 走同一 `GetPriorityTraits`，不掷交换、全为 Common、结果为空时回到 `PriorityUpgrades`；访客抽取就是这个原版函数，所以首跑时各席候选来自同一固定表，但仍按各自 Unit 独立抽取与领取。

份额不经原版拾取演出，`take` 后立即可 `choose`（测试仍先写入“本局已见过该神”，D035）。

**与原“波塞冬专用”的差异**：祝福机会的识别从 `Name == "PoseidonUpgrade"` 改为原版 `GodLoot`；访客可领取的特质从两项（`PoseidonWeaponBoon`/`PoseidonSpecialBoon`）扩展为该席当前轮里任一有 `TraitData` 的普通新增特质（含无槽位特质与 `PoseidonCastBoon` 等）；快照 `heldBoons` 从这两项扩展为任意 `GodLoot` 池中的特质；遭遇奖励观察（`SpawnRoomReward`）记录任意战利品对象或免费房间消耗品；`stage env boon <seed> <池>` 接受任意 `GodLoot` 池名。访客的效果派发（`guest_splash.lua`）仍只处理 `OnEnemyDamagedAction = CheckPoseidonSplash` 的特质：其他神祇的访客特质会被持有并读回，但其战斗效果尚未按访客派发。

离线测试 `texlua tests/reward_cli.lua "<游戏目录>/Content/Scripts" ApolloUpgrade|PoseidonUpgrade|MaxHealthDrop` 加载安装版 Lua 与神祇数据，以原版 `SpawnRoomReward` 生成奖励，经 CLI 完成 list → take → choose，核对：席 1 先领时自己的份额被授予、第一次领取即清除必需对象并解锁出口、物件仍在且席 2 的份额可领；席 2 独立一份、重连保留、未绑定拒绝、回执失败经原版撤回；最后一个在线席领完后物件移除；重复领取读回 `already-taken`。

## 后续原版接入

奖励均等指同一次经过验证的原版机会对每个符合条件的参与者提供一次原版交互。每席由该席原版上下文执行检查和选择，结果可以不同。已证实的零售流程只有当前英雄的赋予上下文；多人归属、同时选择或依次选择的原版入口仍待验证。需要确认 `OnUsed` 的真实角色/物件映射、原版选项归属和提交回执。用房间实例、遭遇实例、奖励机会和已绑定席位组合关联回执；等原版确认再从 `claiming` 进入 `consumed`。不得由网络自行选择或生成奖励，也不得复制一次 `AddTraitToHero` 结果、切换当前英雄或替原版开放出口。

若后续原版适配需要传递一次性操作（使用选中的门、选择当前原版菜单项），它需要可靠有序的意图和可重试的权威结果，连接要绑定席位和当前实例。每个意图需稳定请求 ID，按会话及席位去重，重连重发只返回既有结果。跨房意图在执行前检查房间实例和目标；离开后保留必要的最近请求结果用于拒绝或回执，但旧房的对象和机会不进入新房快照。`RoomLeaving` 或 `RewardConsumed` 可作为确认通知，恢复状态仍从完整快照读取。当前的访客祝福请求用机会标识（房间、奖励、轮次）与绑定席位定位已有选择和领取回执。过期机会在权威端被拒绝。
