# 十字路口本地模式（D068、D069）设计

D068（用户，2026-12-02）：非战斗区（十字路口）改为“个人行为在各自进程里按原版本地运行，只同步数据；权威只管全局同步点”。主线对话集合、主线送礼、世界购买、出发是同步点，由权威载入全员所在的图按原版执行；其他人在本地图里按同步来的位置、动画呈现。

D069（用户，联机总则）：访客与权威协同。
1. **本地行为本地解决**，只同步数据。
2. **改全局数据由访客申请**，权威在申请席上下文里按原版判定执行，再下发。
3. **固定帧同步检验**：各端在固定 tick 对“该席个人分区 + 世界版本”求摘要并与权威比对；不一致时以权威为准重装，计数并读回。

下文按 D069 的术语写：本地行为、申请、执行、下发、同步检验。lead 2026-12-02 审过 §0–§6，§7 六项已按 D068 细则定（见 §7）。

本文回答 lead 的五个问题。前置调研见 `docs/research/hub-two-maps.md`（两张 Hub 图的交互与单位依赖，A–E 五类）。原版出处是本机 Steam v1.143476 的 `Content/Scripts`。用到的用户决定：D022（离线席位）、D025（唯一世界）、D040（访客隔离）、D041（快照只带状态）、D047（席位上下文）、D058/D062/D064（每席钱包、个人进度、送礼与好感随席）、D063（NPC 私聊各自进行）、D065（界面文本键）、D066（主线对话集合）。

## 0. 三种进程角色

| | 木偶模式（现状） | 本地模式（新） | 同步点 |
| --- | --- | --- | --- |
| 何时 | 战斗夜的房间 | 十字路口（`Hub_Main`、`Hub_PreRun`）非同步点时 | 十字路口里的同步点进行中 |
| 访客的图 | 跟随权威的图 | 自己所在的 Hub 图，自己按原版载 | 跟随权威载的那张图 |
| 访客的原版逻辑 | 门禁默认拒绝，只跑本地英雄 | 原版 Hub 逻辑照常（NPC 激活、私聊、武器架、花园、钓鱼……），同步点入口和写盘、平台入口被拦 | 同木偶模式 |
| 权威 | 唯一的玩法执行者 | 世界状态与每席个人状态的仓库与仲裁者，不模拟任何席 | 在发起者上下文里按原版执行同步点 |
| 他席显示 | 快照木偶 | 中转来的位置、朝向、动作 | 快照木偶 |

同步点就是“全员回到木偶模式”的一段，所以没有第四种模式。

## 1. 状态划分

### 1.1 原则

- **个人**（D058/D064）：只有该席自己写，权威按席保存（per-seat-resources §5.4 (a)：存房主世界，按玩家身份索引）。本地模式下该席在自己进程里随便写，事后作为数据上行；不需要仲裁，因为没有第二个写者。
- **世界**（D025）：全队一份。本地进程里原版要写它时，先向权威**申请**（D069-2）；权威在申请席上下文里按原版判定，通过就**执行**写入并**下发**给所有席，申请席这才运行本地原版的演出部分；被拒绝时走原版自己的回退。
- **本夜**（`CurrentRun`）：Hub 里的 `CurrentRun` 是刚结束的那一夜，出发时 `EndRun` 把它存进 `RunHistory`（DeathLoopLogic.lua:524–609，RunLogic.lua:1848）。它的字段按与 `GameState` 对应字段同样的归属划分：`CurrentRun.TextLinesRecord` 跟着 `GameState.TextLinesRecord` 走，`CurrentRun.UseRecord` 跟着 `UseRecord` 走，依此类推。权威上的 `CurrentRun` 只收世界部分，个人部分进该席的“本夜个人记录”，出发时一并归档。

### 1.2 按交互（hub-two-maps 的 A–E 类）

| 类 | 交互 | 原版写的字段 | 归属 | 世界写入的仲裁 |
| --- | --- | --- | --- | --- |
| A NPC 私聊（D063） | `UseNPC` → `PlayTextLines`（InteractLogic.lua:61，NarrativeLogic.lua:190） | `TextLinesRecord`、`CurrentRun.TextLinesRecord`/`HubTextLinesRecord`（NarrativeLogic.lua:356–359）、`TextLinesChoiceRecord`、`SpeechRecord`、`UseRecord`、`NPCInteractions`、`LineHistory`；句末函数可能写别的（例如 `UnblockHubExitForNarrative`） | 非主线句：**个人**（每人各自看一遍，D063）。主线句（D066 要集合的句子）：**世界**，且是同步点，不在本地播 | 主线句不在本地播（§4）。私聊句末函数写到世界字段的，按“世界写入”申请；清单由 dialog 任务的 `mainline_choices.lua` 扩展得到 |
| A 送礼（D064） | 原版送礼菜单（GiftLogic） | `GiftRecord`、`GiftResourceRecord`、送礼对白记录、钱包扣礼物 | **个人**（D064）。主线送礼是同步点（perseat，D066 补充） | 主线送礼走同步点 |
| B 界面 + 数据：个人项 | 银池/武器商店、塔罗、信物架、使魔商店、掮客、邮箱、徽章 | `Resources`/`LifetimeResources*`（钱包）、`WeaponsUnlocked`、`LastWeaponUpgradeName`、`MetaUpgradeState` 等、`LastAwardTrait`、`KeepsakeChambers`、`Familiar*`、`BadgeRank` | **个人**（per-seat-resources §3、§5.1） | 无；换武器重算 `ActiveShrineBounty` 见 §1.3 耦合 1 |
| B 釜的可重复配方 | `HandleGhostAdminPurchase` | 钱包扣费（个人）；`CookStatus[558175]`（釜单槽）、`LastGhostAdminPurchase`、`WorldUpgrades`（世界） | **世界**（追踪实测，§1.3 耦合 2）；产物每个付费席各一份（D061-6 澄清） | 申请 `cauldron`（§1.3 (a)） |
| B 界面 + 数据：世界项 | 釜的关键咒语、化妆品、点唱机曲目 | `WorldUpgrades`/`Added`/`Viewed`/`Revealed`、`WorldUpgradesAdded[Cosmetic_*]`、钱包扣款 | **世界**（扣款是每席个人，D058-2） | 世界购买是同步点（§4）；本地界面里的“购买”按钮改为发起同步点 |
| B 命运之书、记录界面 | `UseQuestLog`、记录/统计/音乐界面 | 查看：`QuestsViewed`；领奖：`QuestsCompleted` 与奖励 | 查看、领奖都是**世界**（D068 细则 3）；奖励每个在线席一份 | 查看：申请 `quest:<名>:viewed`；领奖：申请 `quest:<名>:cashout`，权威执行并给每个在线席各一份奖励（不是集合同步点） |
| B 誓约 | `UseShrineObject` | `ShrineUpgrades`、`ActiveShrineBounty` | **世界**（D068 细则 2） | 打开誓约台的席申请 `shrine` 锁，持锁期间他席打不开；关闭时把改动作为一次执行提交，下发后全员可见；出发以当时的世界值为准 |
| C 英雄单位 | 武器架 `UseWeaponKit`（InteractLogic.lua:2，`EquipPlayerWeapon` CombatLogic.lua:4711）、使魔 `UseFamiliar` | `PrimaryWeaponName`、`WeaponsTouched`、`WeaponsUnlocked`、`EquippedFamiliar` | **个人** | 无。本地模式下单位就在该席自己的图里，原版照常 |
| D 花园 | `UseGardenPlot`（GardenLogic.lua:15） | `GameState.GardenPlots[地块 id]`（种子、成熟、收获）；收获进钱包 | 地块：**世界**；收获物：**个人** | 种植、收获前申请 `plot:<id>`；同一时刻只批准一席。被拒：本地刷新该地块的世界状态，原版再读到“已种/未成熟”就不会执行 |
| D 钓鱼、采集 | `UseFishingPoint`、`UseHarvestPoint`（HarvestLogic.lua:976、329） | 钱包；本夜采集记录（`CurrentRun` 内） | **个人** | 无（每席自己的图里各一份采集点） |
| D 一次性世界对象 | 例如只出现一次的剧情物件、`RecordUse` 的一次性项 | `UseRecord[名]` 等 | 视对象：剧情一次性项为**世界** | 申请 `use:<名>`；被拒同上：刷新后原版看到已用 |
| E 出发 | `UseEscapeDoor`、`UseDreamRunDoor`、挑战石 | `EndRun` → `RunHistory`、`StartNewRun` | **世界** | 同步点（§4） |
| E Hub 内换图 | `DeathAreaSwitchRoom`（Hub_Main↔Hub_PreRun） | `CurrentRun.NextHeroStartPoint`；`ClearPreRunUpgrades`（回 Hub_Main 时） | **个人**（只影响该席在哪张图） | 无；本地换图，不投票（lead 2026-12-02） |

### 1.3 世界写入按计算图分类（D069-2、D070、D071）

**来源**：`tools/research/hub_trace.lua` 在原版脚本上实跑 21 个十字路口交互，用 perseat 的读写追踪器（`tests/lib/rw_trace.lua`）记下每个交互的读集/写集，按 perseat 分区表（`src/gameplay/seat_state.lua`，个人 / 世界 + 合并算子 sum、max、union、once / exclusive）分类，结果在 `tools/research/hub_trace.json`（graphview 格式，每个 action 带 `class`、`serial`、`why`；`--check` 校验）。

**三类**（D070）：
- **第 1 类：写集只在本席个人分区。** 他席不读不写，任意交错等价于串行。本地原版照跑，个人增量事后上行（H4）。实测：塔罗 `TarotEquip`、掮客 `Market`。
- **第 2 类：另有可交换的世界写**（sum、max、union、once）。本地照跑，世界增量按算子归约，与顺序无关。实测：信物 `Keepsake`（`TraitsTaken` union）、命运之书查看 `QuestView`。
- **第 3 类：有不可交换（exclusive）的世界写**，或者读了一个世界键作门槛。不能本地各写各的，只有三条路：
  - (a) **申请 → 权威执行 → 下发**（下面的协议）：同一时刻只批准一席，被拒者刷新后由原版自己的分支回退。花园种植/收获（`plot:<id>`）、命运之书查看与领奖（`quest:<名>:viewed`、`quest:<名>:cashout`）。
  - (b) **租约**：一段时间内只有一个写者，关闭时作为一次执行提交。誓约台 `shrine`。
  - (c) **同步点**（§4）：全员集合，权威在发起者上下文里执行，执行就是唯一顺序。出发 `EscapeDoor`、世界购买（釜的关键咒语 `CauldronIncantation`、釜的可重复配方、化妆品 `Cosmetic`；perseat 已实现的世界购买同步点）、主线对话与送礼。

**分区表造成的第 3 类（交 perseat 改表，改后降为第 1/2 类）**：实测 15 个第 3 类里，多数不是交互本身有世界冲突，而是本夜簿记在分区表里没列，默认成了世界 exclusive：
| 键 | 原版写法 | 应归 | 改后 |
| --- | --- | --- | --- |
| `CurrentRun.BlockTimerFlags` | 动作内加了又删，净变化为空 | 派生（不传） | — |
| `CurrentRun.LineHistory`、`ScreenViewRecord`、`MapStates.<图>`、`CurrentRoom.UseRecord`、`CurrentRoom.AcquiredSlot`、`StoredHeroLocation/Angle` | 本席本地的本夜簿记 | 个人（RUN_PERSONAL） | `NPCChat`、`Gift` → 1 类 |
| `CurrentRun.BadgePurchased` | 本夜“买了第几枚” | 个人 | `Badge` → 1 类 |
| `CurrentRun.NextHeroEndPoint` | 本席出生/走位点（与已归个人的 `NextHeroStartPoint` 同写） | 个人 | `SwitchRoom` → 2 类 |
| `HubPortraitCount` | `math.max` | 世界 max | 同上 |
| `HealthRecord`、`ActualHealthRecord` | `(x or 0) + n` | 世界 sum | `Familiar` → 2 类 |
| `CurrentRun.FishingSuccesses*` | `(x or 0) + 1` | 世界 sum | `FishingCatch` → 2 类 |

改表之前，这些交互照样可以按 (a) 申请执行，结果正确，只是多一个往返。

**真实的世界耦合（lead 2026-12-02 已定）**：
1. **换武器改了全队的混沌试炼**：银池购买与武器架（`WeaponShop`、`WeaponKit`）经 `UpdateWeaponKits` → `UpdateShrineRunDoorArrow`（ShrinePresentation.lua:641）清空并按本席武器重算 `GameState.ActiveShrineBounty`。定为**世界派生**：本地重算只供本席显示，不上行、不检验；权威在出发同步点（§4）按当时的世界誓约值与发起者武器用同一段原版算一次。两个交互降为 1/2 类。
2. **釜的可重复配方不是个人**：写 `CookStatus[558175]`（釜一次只烹一锅）、`LastGhostAdminPurchase` 与 `WorldUpgrades`。按 D061-6 它是**世界购买**，走 perseat 已实现的世界购买同步点（发起 → 在线席确认、各付原价、单槽由权威串行，`hack/world_purchase.lua`），不另开申请路径（同一类事不能两套）；产物按 D061-6 澄清每个付费席各一份。
3. **化妆品不是 once**：买一件会把同位置其他款从 `WorldUpgrades` 删掉（CosmeticsLogic.lua:300–305），并发结果取决于顺序。已在同步点内执行，无需另改。
4. **`QuestView` 删 `QuestsUpdated` 条目**（QuestPresentation.lua:113 `= nil`），对他席触发的置真不可交换。按 (a) 申请 `quest:<名>:viewed`，置真与删除都在权威上按执行顺序落地。
5. **状态写在 `*Presentation` 函数里**：釜扣料、钓鱼结果。authlean 不能把它们当“只演出”替换成空操作（D078），已记给 authlean。
6. **世界时钟**（serialcheck 2026-12-02，第 1/3 类）：原版不按墙钟走时，只按“刻”走——夜里进本夜没进过的房间时 `GamePhaseTick`（RoomLogic.lua:4207），以及 Hub 事件的台词函数 `TimePassesPresentation`、`LoungeRevelryPresentation`、`BecomingCloserPresentation`、`HypnosDream01EndPresentation`（HubPresentation.lua 1279、1575、1994、3185）。每刻跑三个原版函数：`GardenTimeTick` 写 `GardenPlots`（世界独占）、`CookTimeTick` 写 `CookStatus`（世界独占）、`MailboxTimeTick` 写 `MailboxStatus`（个人）。这是权威独占的世界过程（`hack/world_clock.lua`）：访客本地事件调用它们时，门禁转为 `hubClaim{kind=time, target=刻数, arg=函数}`，本地不写；权威跑原版函数一次，每席收世界加个人重装。花园与釜走一次，邮箱按每个在线席在各自上下文里各走一次（原版单人只有一个邮箱；钩原版 `MailboxTimeTick`，夜里的 `GamePhaseTick` 同样适用）。修前两处错误：dialog 的台词函数表把这四个函数标成 L（只演出），共享对话在权威上跳过，走时丢失；本地私聊在访客上走时，写入不上行，下一次检验又被修回。根因是 `tools/research/talk_effects.py` 只认 `GameState.X = ` 直写，漏了经 `pairs(GameState.X)` 或 `local v = GameState.X` 别名的写；已补，重新生成后这四个函数归 A。`GardenPlots` 的可达范围改为 global（每次载图 `DoPatches` 都遍历它，PatchLogic.lua:52）。实机段 `live-hub.ps1 -Only clock`。

**申请 → 执行 → 下发（第 3 类的 (a)/(b)）**：
1. **申请**：本地门禁在交互入口（`UseGardenPlot`、领奖、誓约台、釜……）算出这次会写的世界键（键名见上），带本席读到的世界版本号发申请；交互挂起等回复（一个往返）。
2. **判定与执行**：权威在申请席上下文里用**原版判定**复核（地块看 `ReadyForHarvest`/`SeedName`，领奖看 `QuestStatus`，一次性项看 `UseRecord`），通过就执行**由原版拆出的数据步骤**：原版判定 + 原版数据函数（`AddResource`、`RandomChance` 等在申请席上下文里调），演出留给客户端——与 perseat 的世界购买同一做法，并有原版对照测试（同一前态下原版整条路径与拆出的数据步骤写出相同状态）。**不回放追踪到的写入值**（lead：追踪值依赖当时输入，不同前态下会错）。拆不出数据步骤的交互归同步点 (c)（权威载图按原版执行）。执行后世界版本加一，经 §3.2 的通道下发：申请席收到世界 + 个人分区的重装（它的钱包由数据步骤写入），其他本地席收到世界分区的重装；回 `ok`。
3. **本地演出**：申请席收到 `ok` 后只跑该交互的演出函数（数据已由重装送到）；本地不再跑原版数据部分，避免随机结果（如收获的额外种子）在两处各掷一次。世界分区不上行；不一致由 §3.1 的同步检验发现并修复。
4. **拒绝后的原版回退**：回 `denied` 时附上相关世界写入（例如地块已被收获）。本地先应用，再让原版重新判定：花园读到已收获/未成熟就什么都不做（GardenLogic.lua:24），领奖读到 `CashedOut` 不发奖，NPC 私聊句子已不合格时原版当场重选（InteractLogic.lua:128–134）。都是原版已有的分支，不另写回退。

每个 action 的 `serial` 字段（D071）写明它为什么等价于某个串行顺序：第 1 类是读写集不相交，第 2 类是算子与顺序无关，第 3 类是“权威批准/租约/同步点的顺序就是串行顺序”。

## 2. 木偶模式 ↔ 本地模式

### 2.1 何时切

- **回营对白**（D085，lead 2026-12-02 定为 (a)）：各席在本地跑原版回营演出，死亡数据是同一份（入口提交带的是权威的 CurrentRun，死因、凶手都在 `killHeroAs` 席上下文里写下）。自动播放的主线句只出现在原版死亡演出里：Moros 的 `DeathPresentationTextLineSets`，即 `RoomPresentation.lua` 1631、1676-1711 的 `DoomAppearancePresentation`。死亡演出在权威上以 `killHeroAs` 席运行，down 的 `endNight` 用 `Game:RunSeatEvent(killHeroAs, …)` 把它标为该席事件，于是主线句共享播放、发起者 = killHeroAs、不集合；非主线句在该席访客上私聊播放。Hub 里其余的主线句都是 NPC 交互句（`InteractTextLineSets`，走 §4 主线对话同步点）；回营时访客本地播放的非主线句各席本地。实机段 `live-hub.ps1 -Only nightquest`，第 42 轮通过。
- **进本地**：权威进入 Hub 且没有同步点在进行时。具体是：一夜结束 `KillHero` → `LoadMap(Hub_Main)`（T3）之后；Hub 里的同步点结束后；加入或重连到一个处于 Hub 的会话时。权威在 snap2 的房间字段上标 `mode = "local"`，同时开始发本地模式的数据（§3）。
- **回木偶**：同步点开始时（§4 第 3 步）；出发（`UseEscapeDoor` 是同步点，执行后进入新一夜的第一间房，本来就是木偶模式）。

### 2.2 进本地：装入状态

1. 该席要装入的状态是：世界分区、该席个人分区、本夜（`CurrentRun`，含该席的本夜个人记录与该席英雄表），以及 Hub 会话全局（`CurrentHubRoom` 名，与 `Reset.hubSession` 同一套）。按 §3.2，这份状态在进 Hub 之前就一直在后台串流给该席；进本地这个同步点只发一个提交标记 `hubCommit { version, digest, kind, map, session }`，表示“版本 `version` 可见”。访客收齐这个版本的全部分片、摘要核对一致后才装入。序列化用 `gameplay/value_graph.lua`（D083：与存档、检查点同一种值图格式） 的值图格式（已从测试工具提升进 `src/`）。
2. 访客在内存里装好 `GameState`/`CurrentRun`：世界分区 + 本席个人分区按字段拼成一个原版形状的 `GameState`，这样原版代码不知道有“分区”这回事。
3. 门禁切到“本地”策略（§5.1），然后调原版 `LoadMap(<该席所在的 Hub 图>)`。`CurrentRun.Hero.IsDead` 为真，所以原版 `OnPreThingCreation` 直接返回，`OnAnyLoad` 走 Hub 的 `OnLoadEvents`：从一夜回来是 `StartDeathLoop`（回营演出），同步点之后回来是 `DeathAreaRoomTransition`（`CurrentHubRoom` 已设，DeathLoopData.lua:24–117）。这与本任务已经做好的 `reset new Hub_*` 用的是同一条原版加载路径。
4. 同步点之后回本地时，本地英雄落在权威最后一份快照里的本席位置（加载后原版 `Teleport`）。
5. **Hub 载入时的随机世界值由权威先定**（D069-2）。每个载 Hub 的进程都跑同一段原版，其中随机选值、写不可交换世界键的行在各进程各掷一次，世界分区就从装入起分叉（实机 H2.5 第 9 轮：`W.NextBiomeStateName` 每席修复两次——先修成权威提交时的 nil，权威自己的 `DeathAreaRoomTransition` 掷出值后再修一次）。权威在提交入口状态之前，在 `StartDeathLoop` 处先跑这一行原版（`hack/hub_mode.lua` 的 `ENTRY_DECISIONS`），值随入口提交下发；原版写法是 `x = x or 选值()`，已有值就保留，所以各访客的本地载入与权威自己的载入都沿用这个值，不再掷。现有一项：`GameState.NextBiomeStateName`（BiomeStateLogic.lua:2 `PreGenerateNextBiomeState`，由 Hub_Main/Hub_PreRun 的 `StartUnthreadedEvents` 调用，DeathLoopData.lua:2070、5877）。新的一项由同步检验的差异键发现（§3.1），按同样方式加入。权威状态行 `hubLocal decided= lastDecided=`。

### 2.3 回木偶

1. 收到同步点开始，访客先把未确认的个人增量全部发出，等权威确认（`seatAck`）；该席离线则由权威把它移出同步点（D080），不按时长判定（D079）。
2. 门禁切回默认拒绝，丢掉本地模式的 `GameState`（换成木偶模式用的最小状态；木偶模式本来就不依赖它），再按现有 `Gate.follow` 跟随权威的图。

### 2.4 隔离不变量（D040）在本地模式下

- **零持久化不变**：`Gate.PERSIST`（`RequestSave`、`SaveCheckpoint`、`Save`、`savebinary`、`ValidateCheckpoint`、`InvalidateCheckpoint`、`SaveProfile`、非运行时的 `SetConfigOption`）两种模式都拒绝。原版 Hub 里的保存点（`DeathAreaSwitchRoom` 的 `RequestSave`，DeathLoopLogic.lua:310）照样被拒，地图照样切换（`LoadMap` 不依赖保存结果）。
- **零平台副作用不变**：`Gate.PLATFORM` 照旧。
- **只发允许的消息**：白名单加 §3 的几种上行消息，类别分别记数。
- **显示只来自权威**：改为“本席所在的图由本地原版负责，他席只来自中转”。这是 D068 本身的含义，汇报时要明确它放宽了 D040 第 4 条与 D040 下“本席位置以权威为准”的规则（本地模式里本席位置以本地为准）。

## 3. 同步协议

新消息（`protocol/messages.lua` 校验，访客发送白名单加类别）：

| 方向 | 消息 | 内容 | 频率 |
| --- | --- | --- | --- |
| 访客→权威 | `hubPos` | 所在图名、x、y、朝向、速度、动作（D041 的 act：武器/阶段/开始时刻）、忙碌标记（私聊中、界面中） | 10–20 Hz，只在本地模式 |
| 访客→权威 | `hubDelta` | `seq`、所见世界版本、个人分区的变化（路径 → 值，路径语法同 `trio state`） | 每次交互结束、换图前，及每 1 s 有变化时 |
| 访客→权威 | `hubClaim` | 申请键与其参数、所见世界版本（§1.3） | 按需 |
| 访客→权威 | `hubCheck` | 同步检验摘要（§3.1） | 每个检验 tick |
| 访客→权威 | `hubSync` | `start|join|cancel`、种类（主线对话、主线送礼、世界购买、出发、领奖）、目标对象 id、所在图、目标位置 | 按需 |
| 权威→访客 | `hubState` | §2.2 的整份状态（分片） | 进本地、重连 |
| 权威→访客 | `hubWorld` | 世界版本、写入列表 | 每次世界变化 |
| 权威→访客 | `hubAck` / `hubClaimReply` | 个人增量确认到哪个 `seq` / `ok|denied` 与相关世界写入 | 按需 |
| 权威→访客 | `hubCheckReply` | 比对结果；不一致时附重装的分区（§3.1） | 每个检验 |
| 权威→访客 | `hubPeers` | 每个他席：图名、位置、朝向、速度、动作、忙碌、名牌名。**可见性数据**（D073）：只求最终一致，不进同步判定，不排队重发，新的覆盖旧的 | 中转 `hubPos`，10–20 Hz |
| 权威→访客 | snap2 `room.mode` / `room.sync` | `local` 或同步点状态（集合中：发起者、目标、每席状态：到位/太远/对话中/不在本图） | 同 snap2 |

- **个人增量**：访客每次发送前对个人分区做差分（与上次确认的副本比较），不拦截写入。权威只接受个人分区里的路径，值按 `tools/milestone/state.lua` 的同一套不变量检查（名字是原版名字、计数非负……），违背则拒收该条并在 `hubAck` 里报原因。没有冲突：每席个人分区只有它自己写。
- **世界下行**：`hubWorld` 按版本号递增，访客按序应用到本地 `GameState` 的世界分区；缺号就请求整份 `hubState`。
- **他人显示**：`hubPeers` 里同一张图的他席用现有的英雄木偶（`hack/puppet.lua`，名牌照旧），动画按 D041 用速度和 act 推导（`client/present.lua`）。不在本图的他席不显示（集合提示里列出）。
### 3.2 持续串流与提交标记（D074）

D074：为了网络流稳定（不出现带宽突增），状态数据总是提前、持续地按带宽预算串流过去，串流本身不保证原子性；同步点只**改变可见性**，即发布一个已经完整到达的版本，发布用的提交标记很小。接收端按版本多缓冲：收到某个版本的提交标记之前，串流来的数据不可见，也不参与计算。

**复本**：每个在线席在访客进程里有一份“该席视图”的复本（§2.2 第 1 条的那份状态），平时只缓冲不使用。权威为每席维护“已串到哪个版本”。

**版本与分片**：
- 权威按固定周期（每 1 s，`config.hubStreamPeriod`）为每席比对一次当前的该席视图：按顶层键（`GameState.<键>`、`CurrentRun.<键>`，与 perseat 分区表同一粒度）逐个算摘要（perseat 的 `SeatState.encode`/`digest`），与上次串出的版本比较。变了的键组成一个新版本 `v`，即上一个版本加上这些键的新值。
- 每个变了的键的值按值图编码。`CurrentRun` 内部的引用共享（`CurrentRoom` 与 `RoomHistory` 的最后一项是同一张表）跨键会丢，所以 `CurrentRun` 作为一个整体单元串，`GameState` 按顶层键串。
- 编码结果切成 8 KB 的分片：`hubChunk { seat, v, unit, i, n, bytes }`，`unit` 是键名或 `CurrentRun`。
- 版本清单 `hubVersion { v, base, units = { 单元 = 分片数 }, digest }`：`digest` 是版本 `v` 完整视图的摘要。清单先于分片发出，也很小。

**带宽预算**：每席 64 KB/s（`config.hubStreamBytesPerSecond`），在服务器 20 Hz 的步里平均分配，每步每席最多约 3.2 KB 的分片。快照、事件（snap2/ev2）不计入这份预算，它们本来就是每步的固定流量。按实测检查点大小（100–240 KB），从零开始的整份复本 2–4 s 串完；之后每个版本只串变了的键。夜里每换一间房 `CurrentRun` 变一次，这是主要流量。

**提交标记**：同步点只发 `hubCommit { version, digest, ... }`，几十字节：
- 进本地（§2.2）：版本 = 死亡回营时 `StartDeathLoop` 之前的状态。从上一次串出到这一刻只变了 `KillHero` 的记录与最后一间房，所以在提交之前只剩一小段要串，先按预算串完再发标记。权威记下每席的“提交延迟”，即从同步点触发到该席回执装入为止。
- 汇合（§4.1）、世界执行后的下发（§1.3）：同一套机制，提交的是世界分区的新版本。

**接收端**：
- 按版本缓冲分片；`hubCommit` 到达时，若该版本的单元都已收齐，就拼装（以上一个已提交版本为底，替换变了的单元）、按 `digest` 校验，一致则这个版本可见（进本地时装入）。
- 没收齐就等，权威在提交之后对缺的分片优先补发。
- 校验不一致：丢掉这个版本，回 `hubNack { v }`，权威从头整份重串，同时计数。

**读回**：
- 权威 `status.txt`：每席一行 `hubStream seat= v= sent=<字节> peak=<最大 1 s 窗口字节/s> budget= pending=<待串字节> commits= lastCommit=<v>:<延迟 ms>`。
- 访客 `view-status.txt`：`hubStream v= committed= chunks= bytes= pending=<已收未提交版本> nacks= lastCommitMs=`。
- 每次同步点的实机读回列出提交延迟和峰值带宽。

### 3.1 固定帧同步检验（D069-3）

**比什么**：该席个人分区与世界分区的内容，在约定的同一点上，两边各算一份摘要。

- 个人分区：取该席已确认的增量序号 `S` 那一刻的内容。访客在发出 `seq = S` 的 `hubDelta` 之后、本地个人分区再变之前求摘要；权威在应用完 `seq = S` 之后求。两边内容相同才对得上，所以不受未确认增量影响。
- 世界分区：按世界版本号 `V` 求摘要。访客算的是“已应用到 `V` 的本地世界分区”。

**何时**：权威 snap2 的 tick 是唯一的帧号。访客在收到的 snap2 tick 跨过 `K` 的整数倍时检验一次（`K` 默认 100，即 20 Hz 下每 5 s；`config.hubCheckTicks`）。另外三个固定点各检验一次：进本地之后、每次申请执行之后、回木偶之前。消息 `hubCheck { tick, seq = S, version = V, personal = <摘要>, world = <摘要> }`。

**摘要算法**：perseat 的 `SeatState.encode` 给出键序无关的规范序列化（键排序；数值统一格式；只含数据，函数与引擎对象剔除），`SeatState.digest` 对它求散列。Lua 5.2 的数是双精度，所以散列取两路 32 位 FNV-1a（按字节、模 2^32，乘法拆成高低 16 位以免超出 2^53），拼成 64 位十六进制串。世界分区比较时排除权威专有的簿记（版本号本身、租约表）。

**不一致时**：权威以自己的分区为准回 `hubCheckReply { ok = false, part = personal|world, state = <该分区> }`，访客在内存里整体替换该分区（不重载地图），并把未确认的个人增量丢掉（权威已拒收或从未收到）。地图上依赖世界分区的呈现（例如花园地块的外观）在替换后按原版的刷新函数重画（例如 `SetupGardenPlots` 一类，按交互列在实现里）。

**读回**：
- 访客 `view-status.txt`：`hubCheck checks= mismatches= personal= world= reinstalls= lastTick= lastPart= lastSeq= lastVersion=`。
- 权威 `status.txt`：每席一行 `hubCheck seat= checks= mismatches= last=`。
- 测试包加一个注入：`trio hub corrupt <席> personal|world <路径>=<值>` 在访客本地改一个字段，下一次检验必须报 `mismatch` 并重装，之后再检验必须一致。

- **断线**：权威保留该席个人分区（确认过的部分），释放该席持有的申请租约，`hubPeers` 去掉它，进行中的同步点按 D022/D066 的离线规则不再等它。重连后权威从头整份重串复本（§3.2，按预算），然后发当前版本的提交标记，访客未确认的增量按 `seq` 重发（同一进程还在时）；访客进程重启的，未确认部分丢失（只会丢最后不到 1 s 的个人变化）。
- **权威重启**：Hub 中的个人分区与世界属于权威存档（perseat (a)）；与本稿无关的部分不展开。

## 4. 同步点流程（访客不离开本地模式；lead 2026-12-02 定）

**为什么不回木偶模式**：原设计是全员回木偶模式、权威载 Hub 图、访客跟随。实测访客在木偶模式跟随 Hub 图时原版 `PatchLogic.lua:738` 在最小 Hub 房间上崩溃（实机第 3 轮；`Gate.follow` 因此拒绝 Hub 图），属第 1 类（原版机制）。换路：同步点期间访客留在本地模式，权威只维护状态、客户端呈现（D078 的目标形态）。若某个同步点的原版数据步骤确实需要图上单位，由权威自己载图执行，访客不跟随（出发 H6 就是这样：权威经原版 Hub 内门到门所在图）。

以“席 1 与赫卡忒说主线句”为例，世界购买、主线送礼、出发同一流程：

1. **发起**：席 1 本地 `UseNPC`，选定的句子在主线集合（D066）里。本地门禁不放行原版，改发同步请求（出发是 `hubDepart`，H6）。权威用原版判定复核（§1.3 同一套），合格就开始集合。
2. **集合**（D066）：按 `hubPeers` 的位置判断每席：不在目标所在图、对话中（忙碌标记）、离目标超过原版交互距离（位置来自中转）。读回 `missing=席:map|far|busy`。集合提示照 D066 分角色显示（lang 的 `talk.gather.*` 键）。离线席不等（D080）。
3. **全员到位**：与汇合同一套的冲刷——各访客加本地输入保持、个人增量与可交换世界增量上行、收到回执后就绪（§4.1）。访客不离开本地模式，不载图。
4. **执行**（D078：权威只维护状态，不做显示与人机交互）：权威在发起者上下文里只跑状态部分（dialog 的共享对话数据路径：对白记录与选项状态；perseat 的世界购买与团队送礼；出发的 `UseEscapeDoor` → `StartOver`）。界面、台词与演出由各访客在自己的本地十字路口里按 snap2 呈现（共享对话按 `room.dlg` 画，说话的 NPC 是本地那一个；发起者推进，选项走 D057 投票）。权威上原版自带的演出由 authlean 替换为等时长空操作。
5. **结束**：执行写下的世界与各席个人结果，以世界重装 + 个人重装下发（§3.2 通道，部分提交只带 GameState 单元），访客装入后解除输入保持，继续本地运行。
   出发的第 5 步不同：新一夜的第一间房不是 Hub 图，本地模式结束，访客回木偶并跟随；每席个人装备由各自的个人分区在开局时装到各自英雄（D058-4）。

### 4.1 汇合同步点（D072）

D072：计算图按图（房间、地图）分段，段与段之间是同步点。十字路口里非战斗、非主线的时候，一席进入另一席所在的图就是一个**汇合同步点**。它和 §4 的集合同步点不同：不把全员拉回木偶模式，权威也不载图，只要求汇合的两边先把各自的增量归约到权威，并拿到同一个世界版本，然后在同一张图里继续各自的本地运行。

**按可达性表述（D073）**：每个状态键有可达范围 `reach`（perseat 分区表：`personal`、`map:<图>`、`global`）。在 `Hub_PreRun` 的席够不到 `Hub_Main` 的地块、NPC，反之亦然。两席的可达集合只在 `personal`（各自的，不相交）与 `global` 上可能相交；`global` 键的写入都已按 D070 处理：可交换的按算子归约，不可交换的在申请时由权威执行。所以两席分处两图时，可达集合不相交，行为可以任意交错，不需要同步。一席进入另一席所在的图，`map:<图>` 那一份开始相交，这就是汇合同步点的成立理由。

可见性数据（他席的位置、朝向、动作、外观、远处变化）不在可达集合里，不进同步判定，走独立的最终一致通道 `hubPeers`（§3）：丢帧或乱序只影响显示，下一帧覆盖。

**触发**：本地模式下，某席的本地原版要换图（Hub 内门 `DeathAreaSwitchRoom` 的 `LoadMap`，本地门禁放行时观察到），目标图上已经有别的席（按 `hubPeers` 里各席所在的图）。没人的图不算汇合，照常换图。另一席反过来进入这一席所在的图也一样，判定都在权威上做，只看“进入的那一席”与“图上已有的席”。

**归约顺序**：
1. 进入的一席在发起换图时发 `hubMerge { map, seq = S_in }`：`S_in` 是它此刻最后一个个人增量的序号，世界键在这之前的申请都已执行（第 3 类在申请时就由权威执行，所以世界写入没有待提交的部分）。可交换的世界增量（第 2 类，D070）在这之前一并发出。
2. 权威记下这次汇合 `{ id, map, seats = 进入者 + 图上各席 }`，向图上各席发 `hubMergeReq { id }`。它们立刻把各自未发的个人增量与可交换增量发出，回 `hubMerge { id, seq = S_k }`。
3. 权威按到达顺序应用各席到 `S` 为止的增量：个人增量各写各的分区，可交换增量按合并算子归约。之后世界版本为 `V`，发 `hubMergeDone { id, version = V, acks = { 席 = S } }` 给参与的各席。
4. 各席把世界分区应用到 `V`，在 `V` 上各做一次同步检验（§3.1 的固定点之一），然后解除汇合期间的输入保持。

**汇合期间的输入**：进入的一席在新图载完之后、图上各席在收到 `hubMergeReq` 之后，本地原版加输入保持 `AddInputBlock({ Name = "H2TMerge" })`（本地进程自己的原版输入块），收到 `hubMergeDone` 后 `RemoveInputBlock`。演出、对话这类已经在进行的本地过程不打断，只是不接新输入。保持不设时限（D079：时间不作行为判据）：解除只由通知触发——`hubMergeDone`，或参与席的在线状态变化（D080：上行流停止使该席转为离线，权威把它移出这次汇合，剩下的席满足即发 `hubMergeDone`，计 `mergeDropped`）。

**之后**：两席在同一张图里，`hubPeers` 开始互相下发位置与动作（H3），互相看得到。

**读回**：
- 访客 `view-status.txt`：`hubMerge merges= last=<id>:<map>:<V> held=<秒>`（`held` 只是读回，不作判据）。
- 权威 `status.txt`：每次汇合一行 `hubMerge id= map= seats= acks= version= ms=`。

## 5. 对现有代码的影响

### 5.1 门禁（`hack/guest_gate.lua`）

在现有“默认拒绝”之外加一个“本地”策略：
- 放行 Hub 加载路径（Hub 的 `OnLoadEvents`、`DeathAreaRoomTransition` 的原版函数体）、`SetupObstacle` 原版函数体、`SetupPreActivatedEnemies`/`ActivatePrePlaced`、`UseNPC`、`UseWeaponKit`、`UseGardenPlot`、界面类 `Use*`、`LOCAL_SPAWN`。
- 照拦：`PERSIST`、`PLATFORM`。
- 交给同步点：主线句子的 `UseNPC`、`UseEscapeDoor`/`UseDreamRunDoor`/挑战石、世界购买按钮。它们与现在的 `Gate.exitVoteFromDoor` 一样，把交互转成请求。
- 交给申请：世界键交互（§1.3）。

这是一张按入口名的表，和现在的 `Gate.REJECT`/`INTERACT` 同一种写法。

### 5.2 本席预测（`client/own_seat.lua`）

本地模式下没有权威位置可以对账，本席预测关闭（`pausedBy=local`），HUD 读本地英雄。回木偶模式时照现有“新房间实例重新对齐”处理。

### 5.3 权威端

- **席位上下文（D047）在 Hub 里的作用**：本地模式期间，权威不在任何席的上下文里跑玩法，只在两处用到它：申请复核（在申请席的上下文里用原版判定）与同步点执行（发起者上下文）。个人分区 = 该席上下文交换的那组字段：P4 的 130 个世界英雄字段，加 perseat 的钱包与约 25 个进度字段。所以 **perseat 的字段交换是本方案的前置**。
- **Hub 进房屏障**：`hack/room_sync_hook.lua` 目前只挂在 `StartRoom` 上。同步点要在 Hub 载图时等全员就绪，所以需要在 `DeathAreaRoomTransition` 加第二个挂起点。
- **快照**：本地模式时 snap2 只带 `room.mode`、集合状态和 HUD，不带实体（权威没有在模拟）。
- **p5use 的 vote 分类**：`UseEscapeDoor` 留在 vote（出发是同步点），`DeathAreaSwitchRoom` 从 vote 去掉（Hub 内换图本地进行）。这一条要知会 p5use。

### 5.4 本任务已做的部分

`trio reset new Hub_Main|Hub_PreRun` 与 Hub 检查点不变：它们造的是权威的 Hub 状态，正是同步点和“进本地”时权威发出的那份状态的来源。

## 6. 分阶段与测试

每阶段都按“前态 → 一个转移 → 读回”测，一个转移一条测试（正交）；离线的放在 local 层，在 `tests/lib/stock_world.lua` 上跑原版脚本；实机用 trio，三端读回（服务器、两访客）。

| 阶段 | 内容 | 单测的转移 | 依赖 |
| --- | --- | --- | --- |
| H0（已完成） | `reset new Hub_*`、Hub 检查点 | 原版死亡与 PreRunExit 路径逐叶相等（`tests/hub_stock.lua`） | — |
| H1（已完成，离线） | 状态分区表与序列化：`hubState` 编解码、分区拼装成原版形状的 `GameState` | 往返相等；分区不重叠且覆盖（每个 `GameState` 顶层键恰好属于一个分区或明确列为“派生/不传”） | 分区表需 lead/用户确认（§7） |
| H2（实机通过，第 11 轮） | 模式切换：木偶→本地（门禁本地策略 + 原版 Hub 载入）、本地→木偶 | ① 进本地：访客 `GameState` 与权威所发的分区相等，本地 `CurrentHubRoom` 为目标图，原版 NPC 已激活；`gatePersist`/`gatePlatform` 增量 0。② 回木偶：门禁回默认拒绝，跟随权威图，`viewGuard` +0 | H1 |
| H2.5（实机通过，第 18 轮） | 同步检验（D069-3） | ① 一致：前态本地模式，动作：一次检验 tick，读回两席 `mismatches` 增量 0。② 注入：前态同上加 `hub corrupt 1 personal ...`，动作：一次检验，读回席 1 `mismatch`、`reinstalls` +1、该字段回到权威值，下一次检验一致；席 2 不受影响。③ 世界分区同样一条 | H2、perseat 的 `encode`/`digest` |
| H3（实机通过，第 10 轮） | 位置中转 | 前态：两席本地同图；动作：席 1 本地 `trio teleport`；读回：席 2 的木偶在该位置（误差 ≤ 阈值），不同图时不显示 | H2 |
| H3.5（实机通过，第 16 轮） | 汇合同步点（D072） | 触发：权威收到某席 `hubPos` 换图、目标图上已有在线席。权威发 `hubMergeReq{id,map}` 给参与席；访客加本地输入保持 `H2TMerge`，把个人增量与可交换世界键的增量（`gameplay/world_merge.lua`：相对“与权威共同的世界”快照算出 add/max/union/once 操作，随同一条上行 `seatDelta` 发出，权威按算子归约进世界；排他世界键的 set/del 仍拒收）发出，收到回执后回 `hubMergeReady{id,v}`；全部在线参与席就绪后，权威给每席提交一次世界分区重装并发 `hubMergeDone{id,v}`；访客装入该版本后解除保持并做一次检验。断线的席由在线状态移出这次汇合（不按时长）。重装时本席尚未发出的增量在新世界上重放。读回：权威 `hubMerge id= map= seats= ready= done= dropped= state= ms=`，访客 `hubMerge merges= last= open= held=`，上行 `seatUplink ... merged=`。实机：两席分处两图各自给 `Resources.MixerShadow`（世界库存，sum）+2、+3，席 1 走进席 2 的图 → 权威值 = 原值 + 5，两访客读回相同，互相可见，下一次检验世界一致 | H2.5、H3、H4 |
| H4（实机通过，第 14 轮） | 个人增量 | 上行只有一套（`client/seat_uplink.lua` → `hack/seat_uplink.lua`，与 dialog 的私聊记录共用 `seatDelta`/`seatCommit`/`seatAck` 与同一个版本计数）。访客每个检验时隙先把个人分区相对“权威已确认的分区”（装入值，之后每次回执的值）的增量发出，等回执再检验；检验的个人摘要取已确认的分区，所以个人不一致只可能是两份真的分叉，按权威修复（`hubCheckPersonal = "report"` 时只报告）。读回：① 原版 Hub 载入在本地写的个人记录（语音、出生点）上传后两席个人不一致 0；② 席 1 本地写 `Resources.MetaCurrency` → 权威 `state get --seat 1` 读到新值，席 2 不变，下一次检验一致；③ 权威端 `state set --seat 1` 改席 1 分区 → 检验命名差异键、只修复个人分区、访客读回权威值。断线重连：访客的上行版本从 0 起，权威回重发回执给出版本，访客在其上重建 | H2、perseat |
| H5（收获、并发拒绝、种植实机通过，第 28 轮；誓约台租约第 43 轮；命运之书待做） | 世界申请 | 通道：本地门禁把第 3 类 (a) 交互的本地使用转为 `hubClaim{id,kind,target}`（`Gate.LOCAL_CLAIMS`）；权威（`hack/hub_claim.lua`）按到达顺序逐个服务（即串行顺序，D071）：原版判定 → 在申请席上下文里跑原版函数本身（不回放追踪值；演出由 authlean 去掉）→ 申请席收到世界 + 个人分区重装、其他本地席收到世界重装 → `hubClaimResult{id,ok,why,v}`；被拒回原因并给申请席当前世界，访客原版在新状态上自己再判。park 期间的席位上下文任务用 `Personal.hold/release` 解除 park（世界购买、送礼同用）。地图对象与世界表绑定的（花园地块）在世界重装后按原版载图路径重新 setup（`SetupGardenPlot`，旧植株先销毁）。第一项：花园收获（原版 `UseGardenPlot`，`tests/hub_claim_stock.lua` 在安装脚本上对照原版单人收获：同一前态下地块状态与收获物相同、只进申请席钱包；同一地块的第二个申请被原版条件拒绝）。第二项：种植——访客本地打开原版种植界面（界面在本地），选中的种子（原版 `GardenPlantSeed` 回调）转为 `plant` 申请；权威在申请席上下文里跑从原版 `GardenPlantSeed` 拆出的数据步骤（`hub_claim.lua` `plantData`：种子判定、地块字段、加权结果、`SpendResource`；界面、植株对象、动画与演出留给客户端），对照测试与原版函数在同一前态下逐字段相同；没有种子的席在其上下文里被拒。第三项：**誓约台租约**（§1.3 (b)）——访客本地用誓约台（原版 `UseShrineObject`）时门禁先发 `hubClaim{kind=shrine}`；权威在没有他席持有时把租约给它（只给它回世界分区），他席此时用誓约台被拒（`held by seat N`，什么都不打开）。获批后访客本地跑原版 `UseShrineObject`，界面在本地；门禁在本地模式下观察原版 `ShrineScreenRankUp/RankDown`、`ShrineLogicResetAll`，记下动作（选中项的誓约名）；`CloseShrineUpgradeScreen` 时发 `hubClaim{kind=shrineClose, acts}`。权威在持有席上下文里按顺序跑从原版这三个界面函数拆出的数据步骤（`hub_claim.lua` `shrineStep`：原版的上下限判定、`ShrineUpgradeExtractValues`、`SpentShrinePointsCache`；`tests/hub_claim_stock.lua` 逐个动作与原版函数对照），然后释放租约，持有席收世界加个人重装，他席收世界重装。持有期间持有席不发检验（它的誓约值随打开的界面不同于权威）。持有席离线或换了一次地图载入，租约释放（不按时长）。读回：权威 `hubClaim ... shrine=<席>|none leaseLast=`，访客 `gateShrine asked= granted= denied= closed= open= acts=`、`hubClaim ... lease= leaseSkips=`。本夜的混沌试炼 `ActiveShrineBounty` 按 lead 的耦合 1 定为世界派生：检验不比较（`HubLocal.LOCAL_DERIVED`），出发时权威在发起者上下文里先跑一次原版 `UpdateShrineRunDoorArrow`，再走出发门（读回 `hubDepart ... bounty=`）。命运之书查看/领奖为后续项（等 story 的 `Game:QuestLog`）。实机：① 席 1 收获 → 权威服务、只有席 1 钱包 +1、两访客地块已收获；② 两席几乎同时申请同一成熟地块 → 一个服务一个拒绝、收获总数 1 | H2 |
| H6（实机通过，第 22 轮） | 同步点：出发 | 访客本地用出发门：门禁在本地模式把原版 `UseEscapeDoor`/`UseDreamRunDoor` 转为 `hubDepart{kind,door,map,x,y,reach}`（原版 StartOver 不在访客上跑）。权威开出发集合：每个在线席须在门所在图、门的使用距离内、不在对话中（位置来自中转，D073），读回 `hubDepart ... ok= missing=席:map|far|busy|unknown`；离线席不等，发起者离线则取消。集合完成 → 汇合同一套的冲刷（所有参与席保持输入、个人与可交换世界增量上行、回执）→ 权威执行：解除 park（rest 席回到实时表，原版出发在与十字路口外相同的上下文里跑），若不在门所在图就经原版 Hub 内门 `DeathAreaSwitchRoom` 过去（这段路不给访客发 resume 提交），再对同一个门对象（图对象 id 固定）跑原版 `UseEscapeDoor` → `StartOver` → 新一夜第一间房；它不是 Hub 图，本地模式结束，访客回木偶并跟随（保持随离开本地模式解除）。实机：席 1 在 Hub_PreRun 用门 → 集合（席 2 map）；席 2 换图到门旁 → 集合完成、冲刷、权威出发、两访客跟随新一夜第一间房 | H3、H4、H3.5 |
| H7（主线对话实机通过第 32 轮、世界购买第 35 轮、主线送礼第 42 轮） | 同步点：主线对话、世界购买、主线送礼 | 按 §4（访客不离开本地模式）。主线对话：访客本地原版选中主线句（`gameplay/mainline_choices.lua` 或测试标记）时门禁拒绝本地播放、发 `hubTalk{npc,lines}`；权威（`hack/hub_talk.lua`）找到自己图上的该 NPC，按中转位置集合（missing=席:map|far|busy），集合完成走汇合同一套冲刷（kind talk，输入保持）→ 在发起者上下文跑 dialog 的 `Game:UseNpc`（其主线集合由 `Game.talkGathered` 告知已完成）→ 共享对话进 snap2 `room.dlg`，访客在本地模式里用 `DialogueView` 呈现（`client/guest.lua` 本地分支）→ 对话结束，每席收世界 + 个人重装，`hubMergeDone` 解除保持。读回 `hubTalk ... state=gathering|flush|playing|done`、访客 `talkView shown=`、`hubMerge open=`。世界购买与主线送礼接 perseat 的同一形态为后续项。实机：赫卡忒的下一组句子（权威上原版选的）标为主线 → 席1 本地播放 → 集合（席2 map）→ 席2 到旁 → 两访客本地呈现、保持 → 发起者推进到结束 → 两访客有该记录、保持解除、仍在本地模式 | H6、dialog、perseat |
| H8（实机通过，第 26 轮） | 断线、中途加入 | 本地模式中断线：租约释放、`hubPeers` 去除、集合不再等；重连：整份 `hubState` 重装 | H5 |

## 7. 已定（D068 细则，lead 2026-12-02）

1. 非主线对白的记录按席保存，不需仲裁；主线对白世界一份，走同步点。
2. 誓约是世界写入：打开誓约台的席持锁，提交后全员可见，出发时以当时的世界值为准。
3. 命运之书领奖是世界写入，不是集合同步点；奖励给每个在线席一份。
4. 花园地块归世界，收获物进收获者钱包。
5. 本地模式是 D040 的例外：本席位置以本地为准，本地图里的内容由本地原版显示。
6. 本地模式期间权威停在最近一次同步点或回营的那张图，不载席位单位，只做仓库与仲裁。

个人/世界分区的定义归 perseat：`src/gameplay/seat_state.lua`（`classify` 细到表加键、`extract`/`compose`、`encode`/`digest`），本任务只 import。

## 8. 交接（hub，2026-12-02）

分支 `h2t-hub`。第一段已合入 `h2t-development`（7fa0891）；之后合入 `h2t-development`（`a84f3eb` → 合并提交 `f89ad9c`，重生成 `talk_effects`、`shrineClose` 补 `TaskAlias.wrap`、保留 `hub_claim` 两侧逻辑与 `GardenPlots reach=global`，合并后离线全量 103/103 零失败），并完成 D089 闪回结束同步点与 `serialcheck h35` 违例归零。

### 已完成并实机验证

| 项 | 实机轮次 / 视频 key | 要点 |
| --- | --- | --- |
| H7 主线送礼 | 第 42 轮 `hub/h7gift` | perseat TeamGift 作同步点的执行步骤；dialog 的共享绑定修复后发起者正确 |
| D085 回营主线句 | 第 42 轮 `hub/nightquest` | down 的 endNight 经 `Game:RunSeatEvent(killHeroAs)`：Moros 的主线句共享，发起者 = killHeroAs，不集合；非主线句在该席私聊播放 |
| H5 誓约台租约 | 第 43 轮 `hub/h5shrine` | `hub_claim.lua` 的 `shrine`/`shrineClose`；`shrineStep` 与原版界面函数逐动作对照 |
| 世界时钟（serialcheck） | 第 44 轮 `hub/clock` | `hack/world_clock.lua`；`time` 申请；邮箱按席走；talk_effects 生成器识别别名写；GardenPlots reach=global |
| 一夜结束进入 Flashback_Hub_Main（lead / scale 报告） | 第 48 轮 `hub/flashback`，接着跑的 `hub/night` | 入口挂在任何 Hub 图从外部载入时原版的第一步（`StartDeathLoop` 或 `DeathAreaRoomTransition`，每次载图一次，7fd5aaa）；提交带上所属载图，访客只装入本次载图的提交（2fc53a6）。两访客各装入一次 Flashback_Hub_Main 的入口提交，木偶 1，viewGuard 不变；接着一夜结束回 Hub_Main 也对 |
| D089 闪回结束（`Flashback_Hub_Main` → `Hub_Main`） | `c2e877c` `hub/flashback_end` | 扫描调用 `ConcludeFlashback` 的对白（`HecateHideAndSeek03`、`ChronosNightmare01`）纳入 `mainline_choices.lua`（世界记录 + 主线同步点），访客本地拒绝 `ConcludeFlashback`；任一在线席触发即成为发起者，按 D065/D066 集合并展示中文提示（离线席不阻塞、返回自动继承世界记录）→ 冲刷 → 共享播放 → 权威按 D078 仅执行一次原版 `ConcludeFlashback` 数据步骤（`concludeFlashbackData`，离线逐字段对照 `FlashbackPresentation.lua:788`）并 `LoadMap Hub_Main` → 全队访客以本地模式进入 `Hub_Main`、`SessionState.InFlashback=false`、恢复 UI 与解除 `H2TMerge`。实机同时修掉了三处关联问题：三岔路口 `SeatContext.refresh` 保持 `stockHero` 静息（不因夜终 `IsDead=true` 切到席 2 占位表）、parked `InSeatContext`/`ThreadInSeatContext` 仅切个人分区、`protocol/codec.lua` 增加数字键映射标签 `m` 以编码 `CurrentRun.MapStates` 稀疏整数键 |
| serialcheck `h35` 违例归零 | `fc69c6b` `serialcheck/hub-h35` | `GardenPlots` 的 `reach=global` 合入后重跑 `h35` 实机轨迹（22 行为、22 对有边 / 52 条依据，四类违例全 0），更新 `tools/research/serialcheck_runs/hub-h35/` 与展示页 `graph.json`，`tests.test_serialcheck` 13/13 通过 |

### 备注

1. 一夜结束进入 `Flashback_Hub_Main` 与 D089 闪回结束（`Flashback_Hub_Main` → `Hub_Main`）均已完成并实机通过（见上表）。
2. H5 命运之书（`hub_claim.lua` `quest` 种类）随 `h2t-development`（`a84f3eb`）合入已集成在 `h2t-hub`。

### 已知问题

- 走时申请被批后，访客的釜界面状态要等下次载图才刷新；花园在世界重装后由 `refreshGarden` 重新 setup。
- 租约期间若有他席的申请被应答，持有席也会收到世界重装，界面上的誓约值会暂时回退；关闭时以记下的动作为准，结果正确。
- resume/entry 提交约 1.7 MB，按每席 64 KB/s 预算要 3.5 s；席位多时更慢（scale 关注）。

### 怎么跑

- 离线：`python tests/all.py --tier all`（hub 相关的是 `tests/hub_local.lua`、`tests/hub_claim_stock.lua <Content/Scripts>`、`tests/dialogue.lua`、`tests/stock_seat_down.lua`、`tests/test_choice_gates.py`）。
- 实机：`.\tools\h2t.ps1 trio run --owner hub --cmd "& .\tools\milestone\live-hub.ps1 -Out <dir> -Only <段>"`，段有 h2 h25 h3 h35 h4 h5 h5shrine h6 h7 h7buy h7gift h8 clock flashback flashback_end nightquest night。
- trio 命令：`trio hub <use|plant|buy|gift|shrine|tick|talk|near|next|switch|depart|get|corrupt|...> <席> ...`（`tools/trio/trio.ps1` 的 hub 说明）。
- 发布：`$AGENT_SERVER_TMP/pubrun.py <out> <commit> <meta.json>`，带 `--key hub/<段>`。
