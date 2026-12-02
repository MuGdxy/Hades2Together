# 每席资源与个人进度（perseat 第一段）

依据：D057-2、D058（1 剧情钥匙进世界库存、3 掉落每席一份、4 个人进度存房主世界、5 工具解锁世界装备个人、6 誓言全队）、D062、D064、D066 补充、D068-1、D069–D074、lead 2026-12-02（本地状态镜像只做一套）。研究底稿：[per-seat-resources](research/per-seat-resources.md)。原版出处为本机 Steam `Content/Scripts`。

## 1. 分区表（个人 / 世界 / 派生）

`src/gameplay/seat_state.lua`（纯数据，hub/dialog 共用同一份定义），生成的表 `tools/research/seat_state.tsv`（graphview 输入）。

- **GameState 全部 253 个顶层键**（原版代码 `GameState.X` 与数据需求路径 `{"GameState","X"}`，Debug/Test 文件除外）恰好各属一类：**个人 69、世界 161、派生 23**。`tools/research/seat_state.lua --check`（`tests/all.py` 的 `lua/seat_state_scan`）扫描原版脚本：有未分类键或分类表里有原版不再使用的键都失败；每行的出处（where）取扫描到的首个写入点（无写入取首个使用点），不手写。
- **个人**：钱包（`Resources`、`LifetimeResourcesGained/Spent`、`ResourcesViewed`、`UnviewedLastResourceGained`、`ResourcesInEscrow`、卡戎点、邮箱/经纪人兑换、商店钉选）；装备与解锁的“装备”部分（`PrimaryWeaponName`、`LastWeaponUpgradeName`、`WeaponsUnlocked` 的武器/形态、`LastAwardTrait`、`KeepsakeChambers`、`EquippedFamiliar`、使魔升级/服装、塔罗 `MetaUpgradeState` 与布局、`BadgeRank`）；送礼与好感（`GiftRecord`、`GiftTextLinesOrderRecord`、`GiftResourceRecord`、`GiftPresentation`，D064-1）；非主线对白记录（`TextLinesRecord`、`TextLinesChoiceRecord`、`SpeechRecord`、`NPCInteractions` 等，D068-1）；本席界面与教程状态。
- **世界**：咒语/装饰/点唱机、`FamiliarsUnlocked`（D058-5）、誓言（D058-6）、命运之书、花园地块、剧情标记与阶段、夜的历史与统计、终身战绩。每个世界键标**合并算子**（D070）：sum 63、union 23、max 7、once 24、exclusive 44；why 列写明可交换理由或为何互斥（D071）。
- **派生**：原版由其他键重算的缓存（夜历史缓存跟世界，塔罗花费缓存跟个人）。
- **分拆表**（同一张表里个人与世界条目并存，按“表+键”分类）：`Resources` 里的剧情钥匙 `HadesSpearPoints`、`MixerMythic`、`MixerShadow`（D058-1、D061-6）为世界库存；`WeaponsUnlocked` 里的工具 `Tool*` 为世界（D058-5）；`TextLinesRecord`/`TextLinesChoiceRecord`/`CurrentRun.HubTextLinesRecord` 里的主线句（dialog 的 `mainline_choices.dialogues`，经 `SeatState.setMainline`）为世界。
- **CurrentRun**：21 个随席键（13 个随 GameState 同名记录，如 `TextLinesRecord`、`ResourcesGained/Spent`、`GiftRecord`；8 个本席本夜簿记：`NextHeroStartPoint`/`NextHeroEndPoint`/`StoredHeroLocation`/`StoredHeroAngle`（本席位置，Hub 内换图是个人行为）、`BadgePurchased`、`LineHistory`、`ScreenViewRecord`、`MapStates`（只在回到同一张图时重放，一夜内这只发生在各席本地运行的 Hub，D068））；58 个本夜计数记录标 sum、`HubPortraitCount` 标 max、`ActivationRecord` 标 once；2 个派生（`BlockTimerFlags` 动作内加了又删、`ErisCurseDamageMultiplierDisplay`）；`CurrentRoom` 本身仍是世界 exclusive，但逐项分类（`classify("CurrentRun.CurrentRoom", "UseRecord")` 或 `classify("CurrentRun.CurrentRoom.UseRecord")`）：`UseRecord` 等 12 个房间计数 sum（`UseRecord` 与 GameState/CurrentRun 的同名记录是同一次 `RecordUse` 计数），`AcquiredSlot` 派生（只写无读）；其余 CurrentRun 键默认世界 exclusive（权威运行的房间/遭遇/奖励）。英雄相关的 CurrentRun/MapState 字段是 P4 的随席字段（seat-context §11）。
- **可交换写扫描**（hub-local.md §1.3 “分区表造成的第 3 类”之后加）：同一扫描找原版对 `GameState.X`、`CurrentRun.X`、`CurrentRun.CurrentRoom.X` 的赋值，左右同一路径的 `(X or 0) + n`、`X - n`、`math.max(X, v)` 算可交换写（`X = X or v`、`X = {}` 算起始/重置）；一个键除起始/重置外只有可交换写，却落在 exclusive（默认或表里写 exclusive）就失败（`commutativeWrites keys= leftExclusive=`）。P4 的英雄字段与 `CurrentRun.Hero` 不在此表。hub 所列之外另查出 CurrentRun 38 个计数（驱魔/采集/采矿/挖掘的成功失败、商店购买、曲目、时间等）、`CurrentRoom` 11 个、GameState 3 个（`EasyModeLevel`、`FrogPetRunCount`、`SpellSummons`），逐个看原版写法后改为 sum；有其他写法（如 `NumRerolls = GetTotalHeroTraitValue(...)`）的键不算。
- hub 列表逐项核对结论：`LineHistory`、`ScreenViewRecord`、`MapStates`、`StoredHeroLocation/Angle`、`BadgePurchased`、`NextHeroEndPoint` 个人；`HubPortraitCount` max；`HealthRecord`/`ActualHealthRecord`（GameState 与 CurrentRun）与 `*Successes*`/`*Fails` sum；`BlockTimerFlags` 派生；**`CurrentRoom.UseRecord` 归世界 sum 而非个人**：它在跑图时是全队共用房间的记录（音乐与对话条件读“本房间用过某物”），与 `GameState`/`CurrentRun.UseRecord` 同一次计数；Hub 本地模式下各席载的是自己的房间表，本来就不共享。`CurrentRoom.AcquiredSlot` 派生（原版只写不读）。另发现 `CurrentRun.NumRerolls`/`NumTalentPoints` 由英雄祝福值算出、按英雄花费，属 P4 英雄字段，已交 P4（不进本表：新一夜时它们要按该席英雄重算初值，P4 的字段机制有初值）。
- **可达性**（D073）：reach 列：个人键 personal；世界键 global，花园地块 `map:Hub_Main`（DeathLoopData.lua:4083 HubGardenPlot 在 Hub_Main）。显示数据（他席位置、朝向、动作、外观、名牌）单列 `Display.Seat`，`layer=display`，不进同步判定。

接口（`SeatState.*`）：`classify(tbl, key)`、`personalKeys(root)`、`extract(GameState, CurrentRun)`（个人分区深拷贝，去掉世界条目）、`worldOf`、`compose(world, personal)`（原版形状）、`encode`（键序无关规范串）、`digest`（两路 FNV-1a32，16 位十六进制）、D074 串流：`diff`/`apply`（表+键粒度增量）、`chunk`（按字节上限分片，`{v, base, i, n, ops}`）、`assemble`（缺片报缺号）、`commit`/`verify`（提交标记 = 版本 + 摘要，摘要不符不发布）。

## 2. 随席交换（权威端）

`src/hack/seat_personal.lua`，由 `seat_context.lua` 的 `setHero`（与 P4 字段交换同一个切换点）驱动：席位上下文把 `CurrentRun.Hero` 换成某席英雄时，GameState 的个人顶层键与 CurrentRun 的个人记录指向该席的表（标量直接换值）。所以原版代码在某席上下文里读写的就是该席的钱包与装备，原版函数不改。

- **按玩家身份存**（D058-4、D060-4）：每席状态以名册显示名为键（net 阶段换 Steam ID）；同一玩家换了座位仍取回自己的状态。持有世界的席换了玩家时，先把世界里的值存给原玩家。
- **模板与中途加入**：首次接入时存档自身的个人值是模板（房主世界的“存档本人”），第一位玩家从模板开始；之后新出现的身份随机复制一名在线玩家的个人状态（D058-7，按身份哈希选取，同一身份重来选同一人；读回 `seatPersonal copied= origins=<身份><来源>`）。`seatctx off` 把模板放回 GameState，世界条目移回模板表；再 on 时各席状态仍在。
- **世界库存与分拆表**（第二段第 5 项改）：世界条目只存在一处——当前在 GameState/CurrentRun 里的那几张表（持有世界的席的表，或模板）。切换时按 `SeatState.worldKeys`（剧情钥匙 3、工具 8、主线句约 40 加测试标记，已知短表）把世界条目从离开的表移到进来的席的表；各席存着的表只有本席条目。于是原版看到的每张表都是普通的原版形状：读、写、`pairs`、裸 `next`、`IsEmpty`、`DeepCopyTable`、存盘都看得到世界条目。第一段的转发元表对裸 `next` 不可见，这是实现层根源（第 3 类），改机制而不是逐个调用点补。
- **一夜**：CurrentRun 的个人记录按（玩家，这一夜的 CurrentRun）存；新的一夜（原版 `StartNewRun` 换了 CurrentRun）各席从空表开始，钱包等 GameState 值保留。
- **唯一写入口**：`Game:SeatPersonalApply(seat, ops)` → `Personal.applyOps`（lead 2026-12-02：dialog 的本地私聊结果、hub 的个人增量都走它）。ops 为 `SeatState.diff` 的表+键操作；逐路径 classify，只写该席个人条目（写进该席的实时表，无论它此刻是否持有世界），世界路径（剧情钥匙、工具、主线句、任何非个人键）拒收并计数（`seatPersonal applied= applyRefused=`）；写完该席版本加一并重算摘要，返回 `{applied, refused, version, digest}`。
- **共享对白记录写入每席**：`Personal.writeEach(P, g, seats, root, key, entry, value)`（dialog ③：非主线共享对白写入每个在线席；离线席补写是第二段）。
- 读回：`wallet [seat] [资源 ...]`（发行包）：每席 `id owner digest walletDigest 资源=数量`、`inventory`、`seatPersonal keys attached owner players swaps created attach wrapped runReset inventory`；`seatctx status` 末尾也有 `seatPersonal` 行。测试包 `wallet set <席> <资源> <n>`（前态：写入该席钱包，剧情钥匙写入世界库存）。trio：`trio wallet ...`。

## 3. 掉落每席一份

原版资源掉落（`UseConsumableItem`，InteractLogic.lua:979 → `AddResources`）在领取席的上下文里运行，进该席钱包。每席各有一份掉落物由 p5use 的统一份额模型（`gameplay/shares.lua`、`hack/seat_use.lua` 的 pickup：每席一份、物件留到所有在线席领完）提供；本分支在 p5use 合入前只验证钱包一侧（离线：两席各在自己上下文跑原版 `UseConsumableItem`，各 +1；只一席领时另一席不变）。p5use 合入后 `live-perseat.ps1 -Drop` 跑 boss 掉落两席各 +1（lead 决定 (a)）。

## 4. 访客端呈现（规则 9）

`gameplay/seat_wallet.lua`：权威每步读各席钱包视图（本席条目 + 世界库存），按摘要变化分版本，经 snap2 的 `own.wal`（只发给该席连接，`{v, r}`，新版本或每 5 s 发全表）。访客 `client/wallet_hud.lua` 画一行“钱包：…”（本窗口语言，资源名用原版文本键），**只是显示**（D073 可见性层）：访客本地 GameState 的镜像只有一套，由 hub 的版本通道负责（lead 2026-12-02）。读回 `view-status.txt` 的 `walletHud seat v digest shown wallet text`，digest 与权威 `wallet` 的 `walletDigest` 相同。

## 5. 计算图（D070–D074）

- 追踪器 `tests/lib/rw_trace.lua`：在 stock world 上用代理表包住 GameState、CurrentRun 与单位表，跑一次原版函数，记录表+键粒度的读写集；每项带 part/merge/reach/kind（state|effect）；按写集分 1/2/3 类并给出可串行化理由（serial）；同一世界键既读又写的 2 类在理由里注明“读仅用于增量”的前提；按记录顺序给 fence（effect 键的写者 → 之后的读者）。输出 graphview 的追踪 JSON（segments、barriers、fences）。D078：写集不含任何 state/effect 键的动作标 `presentationOnly=true`，并分开两种等待（D079 澄清）：`fixedWait` = 原版 `wait(n)` 写死的秒数之和（原版规则，权威保留同样时长的空等待即与原版串行等价）；`eventWait` = 原版等的事件（`waitUntil` 的事件名）——权威不演出时改为等客户端通知或轮询状态，超时只做保护。边界：追踪器只看 Lua 状态表，看不到引擎调用；只写引擎世界（`Teleport`、`Destroy`、`Kill`、`SetUnitProperty` 等）的函数也会显示为 presentationOnly，替换前须核对引擎调用清单。
- `tools/research/seat_trace.lua` → `tools/research/seat_trace.json`：领取资源（1 类）、个人花费（1 类）、剧情钥匙（2 类，sum）、领 Boss 材料（2 类：本夜 `ConsumableRecord` sum）、示例易伤写/读（3 类 + 1 条 fence）、原版 `ResourceGainPresentation`（presentationOnly，fixedWait 0.5 s）。

## 6. 离线验收

`python tests/all.py --tier all --lua <luatex>`；本任务的条目：

| 测试 | 内容 |
| --- | --- |
| `lua/seat_state_scan` | 原版脚本全部 GameState 顶层键恰好一类，TSV 与扫描一致 |
| `lua/seat_personal` | 原版 GameStateInit 的键全部已分类；分拆规则；两席钱包互不干扰（原版 AddResource/SpendResource，Lifetime 与本夜记录随席，模板不变）；剧情钥匙一席得、全席同值（原版 IsGameStateEligible、HasResource、pairs），花一次全席归零；原版 UseConsumableItem 两席各 +1、一席领另一席不变；装备随席、工具解锁世界；世界键一张表；静止值=代表席；新的一夜；extract/compose/encode/digest；D074 分片乱序拼装、缺片不发布、摘要校验；writeEach；seatctx off/on；按身份换座 |
| `lua/seat_wallet` | 钱包版本、own.wal 发送规则、协议校验与编码、访客保留最新版本 |
| `lua/seat_trace` | 追踪器对原版钱包动作的分类与 fence，JSON 与提交的一致 |

## 7. 实机读回（trio，`tools/milestone/live-perseat.ps1`）

`.\tools\h2t.ps1 trio run --owner perseat --expect 20m --cmd "& .\tools\milestone\live-perseat.ps1 -Out <dir>"`

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| take | 检查点 bossF，CLI 把赫卡忒推到末阶段并击杀（材料在地上），`wallet set 1 MixerFBoss N`、`wallet set 2 MixerFBoss M` | `reward take 1 <材料>` | 权威：席 1 N+1、席 2 仍 M；访客 1 HUD 显示 N+1、访客 2 显示 M，HUD 摘要 = 权威 walletDigest；木偶数 > 0、viewGuard errors 增量 0 |
| drop（p5use 合入后） | bossF，读两席钱包 | `boss kill`，两席各领自己的份额 | 两席各 +1 |

结果：

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| run1 `perseat-20261202-072547` | 前态失败：推进脚本先判无敌，赫卡忒在召唤阶段一直无敌 | 改用 live-boss 的 `Push-LastStage`，抽成 `boss-common.ps1` |
| run2 | 未开始（无视频）：trio 热更新超时 | presence 分支的常驻对象格式与他人代码互不兼容（presence 已修：`STATE_SCHEMA` 不同就重启） |
| run3 `perseat-20261202-081141` | 前态推到末阶段后脚本缺 `Unit-Text` | 一并移入 `boss-common.ps1` |
| run4 `perseat-20261202-082823` | 前态完成、`wallet` 读回正确；读回脚本解析覆盖席号 | 修解析；同时发现未持有世界的席每次读钱包复制一次模板（`wrapped=3904`），改为首次读时建一次（run6 为 88） |
| run5 `perseat-20261202-085515` | 动作与钱包读回全部符合（3→4 / 7、两 HUD、摘要一致、viewGuard +0）；木偶数读回取错字段 | 改读访客 `view-status` 的 `puppets count=` |
| run6 `perseat-20261202-090619` | **全部通过**：权威席 1 3→4、席 2 仍 7；访客 1 HUD「钱包：金币 6  余烬 4」、访客 2「钱包：余烬 7」，HUD 摘要 = 权威 walletDigest（a027ac47…/f2159b47…）；木偶 17/17；viewGuard +0/+0 | — |

drop（boss kill → 两席各 +1）等 p5use 合入后跑（lead 决定 (a)）。

## 8. 第二段

每项按 `docs/architecture-target.md` 第 3 节审核清单：归属 / 计算图分类与串行等价理由 / 可达与可见 / 根源三类与折中 / 测试正交。

### 8.1 世界购买各付原价（D058-2、D061-6 澄清、D061-7）

`src/hack/world_purchase.lua`。`buy start <席> <WorldUpgrade>` → 在线各席 `buy confirm <席>`（离线席不等、不付）→ 权威执行：① 每个在线席在自己上下文用原版 `GetResourceAmount` 核对价格，任一席不够整体拒绝，读回差额 `<席>:<资源>:<有>/<需>`；② `PurchaseRequirements`（团队视图）；③ 每席在自己上下文原版 `SpendResources` 扣原价；④ 在发起者任务里写世界效果一次（原版 `AddWorldUpgrade`、`RemoveCosmetics`、`OnPurchasedFunctionName`、`LastGhostAdminPurchase`、`OnActivateFunctionName`、`ActivateConditionalItem`、`ActivateUnits`、`CookStatus`/`OnActivateFinishedFunctionName`）；⑤ 产物：普通资源每个付了原价的席各一份（有熬制时间的配方在原版 `UseCauldronCookComplete` 时发给每个付款人，离线付款人直接写入其分区），世界库存清单内的（`MixerShadow`）一份进世界库存。`buy cancel`、`config.worldBuySeconds` 超时保护（D079）。原版界面购买 `HandleGhostAdminPurchase` 在权威上改为发起同一个世界购买（D037 一个入口）。读回 `buy status` / `status.txt` 的 `worldBuy pending= last=<done|refused|cancelled|timeout> ... paid= shortfall= counts=`。

团队视图（D061-7）：数据需求里读 `GameState.Resources/LifetimeResourcesGained/LifetimeResourcesSpent` 的路径条件，按在线各席的最大值求值（任一席持有即成立；“没有”= 没有任何一席有），同一张需求表里的其他条件照原版；原版 `RequireAffordableGhostAdminItems` 按物品逐席在各自上下文调原版判定，“买得起”= 某物品每个在线席都买得起。

- 归属：权威状态（世界购买是同步点）；界面只在客户端（D078），权威不开釜界面。
- 计算图：同步点（屏障）。扣款写各席个人分区（1 类，各席只写自己的），世界效果写 exclusive 世界键一次；串行等价：确认齐了在权威上按“检查→全员扣→世界效果”一次执行，等价于所有席在该点前后串行。
- 可达/可见：钱包与世界升级是可达数据；釜界面与演出是显示。
- 根源：**原版机制不支持**——原版把扣款写在演出函数里（`GhostAdminPresentation.lua:194 CauldronResourceSpendPresentation`，由 `DoGhostAdminPurchase` 调），且只有一个付款人“那个英雄”。折中：权威执行购买的数据步骤（与 D078“权威执行数据函数、客户端呈现”一致）；离线测试与原版单人购买路径逐项比对 GameState（等价）。离理想差：演出函数里若再藏状态写入需追踪器（presentationOnly/读写集）逐个确认。
- 测试：`tests/seat_world_buy.lua`（9 项：一席不够整体拒绝、都够各扣一次世界写一次、离线不付、产物每席/世界一份、与原版等价、团队视图两种、原版界面路由、控制回复的请求号）。
- 实机（`live-perseat.ps1 -Only buy`）：第 1 轮 `perseat-20261202-095043` 前态正确，`buy start` 回复的请求号写在第二行、trio 控制通道只认首行，判为无回复（已修，离线加检查）。第 2 轮 `perseat-20261202-095630`**全部通过**：
  | 测试 | 前态 | 动作 | 读回 |
  | --- | --- | --- | --- |
  | buy short | 未买；席1 摩利 1、席2 摩利 0 | `buy start 1 WorldUpgradeToolsShop`、`buy confirm 2` | `refused reason=short shortfall=2:PlantFMoly:0/1`；两席不变；未买；访客 HUD「摩吕草 1」/「空」，摘要 = 权威；viewGuard +0 |
  | buy ok | 未买；席1 摩利 1、席2 摩利 2 | `buy start 2 ...`、`buy confirm 1` | `done paid=1,2`；1→0、2→1；`WorldUpgrades`/`WorldUpgradesAdded` 为 true；HUD「空」/「摩吕草 1」；木偶 20/20；viewGuard +0 |

### 8.2 主线送礼团队事件（D064 补充）

`src/hack/team_gift.lua`。`gift <席> <npc> <资源> [数量]`：在送礼者上下文用原版 `GetRandomEligibleTextLines` 选出这档礼物对白；普通档是送礼者自己的（原版 `GiveGift`，只写其分区）；主线档（`mainline_choices.gifts` 的门槛档及其前置档）是团队事件：每个在线席都要付得起（否则整体拒绝并读回差额）→ 发起者原版 `GiveGift`（对白经 dialog 的 `Game:RunSharedDialogue` 全队一起看：共享与发起者绑定在发起任务及其派生任务上，wait 之后仍有效）→ 其他在线席在各自上下文原版 `SpendResources` 扣一份并写入同样的送礼记录（`Game:GiftRecords`：`GiftLogic.lua:201-228` 与 `NarrativeLogic.lua:356-357` 的那几条）→ dialog 的主线账本事件带上 `gift`，供离线席补写。读回 `gift status` / `teamGift ...`。

- 归属：权威（同步点）；对白呈现在客户端（dialog）。
- 计算图：同步点；每席写自己的个人分区。
- 根源：**原版机制不支持**——原版一次送礼只有一个送礼者；其他席的记录由 `GiftRecords` 写，离线测试证明它与原版 `GiveGift` 为送礼者写的记录逐项相同。
- 边界：NPC 在送礼对白末尾调用的 `GiveGiftDirectly`（信物）仍只在发起者上下文运行，其他席是否也得信物待定（D064-1 说信物每席一份，写入哪些键需再盘一次）。原版界面送礼 `SelectGift`→`GiveGift` 在权威上尚未路由到 `TeamGift`（客户端界面接入时用同一个函数）。

### 8.3 离线补写（D066 补充）

`Game:TalkMainlinePerSeatWrite(seat, event)`（dialog 的 `TalkMainlineCatchUp` 在该席重新上线时调用）：事件带 `gift` 时为该席写同样的送礼记录，不扣资源；主线对白本身的记录是世界一份，上线即可见，无需补写。

### 8.4 中途加入（D058-7）

见第 2 节“模板与中途加入”。`tests/seat_personal.lua`：第三位玩家加入时复制在线玩家之一的钱包与装备，是复制不是共享，同一身份选择稳定。实机核对与按人数缩放难度见 [scale](scale.md)。

### 8.5 分拆表与裸 next（第 5 项）

见第 2 节“世界库存与分拆表”。`tests/seat_personal.lua`：世界库存在 `pairs`、裸 `next`、无元表、`DeepCopyTable` 下可见；工具（世界）在另一席上下文的 `IsEmpty` 与整表拷贝里可见；`tools/research/seat_state.lua --check` 核对原版武器商店的每个 `Tool*` 物品都在 `SeatState.TOOLS` 里。

### 8.6 存盘（D058-4、D060-3）

`Personal.saveWith`，由 P3 的存档守卫 `Game:GuardSave` 调用（`config.saveWithSeats = true` 时）：在原版玩家单位那一席的上下文里（`CurrentRun.Hero` = 原版自己的英雄、P4 字段是它的），把每位玩家的个人分区按身份写进 `GameState.H2TPersonal`（H2T 命名空间，原版不读；世界条目不在其中），GameState 的原版个人字段放回存档本人的值（模板，世界条目移入），然后让引擎存盘，之后恢复在线状态。读档（新的 GameState）在接入时取回各玩家（`importSave`，本夜记录在 `CurrentRun.H2TRunId` 一致时一并取回）并删掉命名空间。离线：存 → 读后每席摘要与存前相同。

**结论（第三段，lead 选 (c)）**：机制已就绪、离线往返摘要一致，但 `saveWithSeats` 默认仍关。实机第 1 轮（`perseat-20261202-103006`）存盘经守卫放行却没有文件写出、读档 `imported=0`。查明的根源：trio 实例以 `/AllowSaveLoad=false` 启动，引擎记 `ProfileManager.cpp:191 Can't save load`，整体不存不读；同时 `ProfileManager.cpp:46 Loading default profile C:\Users\<用户>\Saved Games\Hades II Profile1`——默认存档档案按 Windows 已知文件夹 Saved Games 解析（注册表，不受实例的 `USERPROFILE` 影响），指向用户真实存档目录，没有证据表明 `/DevSavePathStr` 能把存档文件重定向到包内；旁证是用户真实 `Saved Games\Hades II\Screenshots` 里有 trio 实例写入的截图。所以在 trio 上打开 `/AllowSaveLoad` 会读写真实存档，不能安全重定向（硬性要求第 ④ 条：停下）。发行前需在单独的机器或账户上做一次“存 → 读档 → 各席摘要比对”再打开。测试包 `perseat save|load` 只在 `config.testAllowEngineSave`（有隔离存档目录）时执行，否则拒绝。

### 8.7 trio state 分区感知（测试工具，第 7 项）

`trio state set|get|apply|dump --seat <n>`：服务器按分区表分类每条路径；个人路径不带 `--seat` 拒绝（否则写的是此刻持有世界的那一席），带了则经 `Game:SeatPersonalApply` 写该席分区（深路径按“表+键”整条改写）；世界路径照旧走 mprim 的事务与不变量；`get --seat` 读该席值，`dump --seat` 导出该席视图（含全部个人键）。根源：第 3 类（工具不知分区，各功能各写一套，如 dialog 的 `npc record`）。测试 `tests/state_partition.lua`。

## 8b. 第三段

- **回赠信物**（D064 补充 2）：主线档送礼里每个付了礼物的在线席各得一份信物：`Game:GiftKeepsake` 在该席上下文里跑原版 `GiveGift` 末尾的那段判定（`GiftLogic.lua:249-260`：此 NPC 的 `GiftData` 里第一档要求成立、该席还没拿过的信物，写 `GiftPresentation`/`NewKeepsakeItem`），不播演出；发起者由原版自己给。离线席没付礼物，不给（上线补写只写送礼记录）。读回 `teamGift ... keepsakes=<席>:<信物>`。
- **原版送礼界面路由**（D037/D078）：权威上原版 `GiveGift`（送礼菜单 `SelectGift` → 背包界面 → `GiveGift`）经钩子进 `Game:TeamGift`（同一函数，带界面选好的对白档），TeamGift 自己发出的那次原版调用凭一次性令牌直通（原版 `thread()` 立即运行任务，`Main.lua:413-418`，令牌不会遗留）。
- **剧情重置托管逐钱包**：根源属**原版机制不支持**——原版 `DoStoryReset`（`StoryResetLogic.lua:179-187`）只把“那个钱包”的两种守卫材料放进托管，片尾 `HubPostCreditsStartPresentation`（`HubPresentation.lua:5666-5673`）只还给它。剧情重置是世界事件，每位玩家的钱包都应同样处理：原版照常为运行它的那一席做，其他每位玩家（在线、离线、本次未入座的存档玩家）做同样的数据步骤；归还时在线席在自己上下文用原版 `AddResource`（来源 Escrow），离线写入其分区并记终身获得。测试 `tests/seat_world_buy.lua`。
- **团队视图对 `LifetimeResources*` 用各席最大值**（保留）：与 D061-7“持有类条件任一席满足”同一语义——`LifetimeResourcesGained.X >= n` 读作“有一位玩家累计获得过 n”，团队里任一位满足即可；用合计会让几位各得一点的玩家合起来解锁需要单人累计的内容（例如花园要求单人累计摩利 6），与“每人收入与原版单人一致”（D058-3）的设计不符。

## 8c. 第四段：权威自有存档（D083）

`src/hack/h2t_save.lua`。保存不走引擎存档路径（§8.6：trio 实例 `/AllowSaveLoad=false`，引擎的存档档案按已知文件夹指向用户真实 Saved Games）。

- **时机**：原版每个自动存档点都调 `RequestSave`（换房 `LeaveRoom`、一夜结束 `KillHero`、营地门、出发）；权威在它上面挂钩（hooks 主人 perseat），先写 H2T 自有存档，再让原版照常（其引擎存档仍由 P3 守卫处理）。
- **内容**：在原版玩家单位那一席上下文里，`Personal.saveWith` 把 GameState 的原版个人字段放回存档本人的值（世界条目在内）并把每位玩家的个人分区按身份放进 `GameState.H2TPersonal`；文档 = `{version, kind=h2tsave, seq, savedAt, map=StartNextMap, gameState, run=CurrentRun, digests={world, players}}`，用 H2T 值图格式（`src/gameplay/value_graph.lua`；原来测试检查点的 `tools/milestone/persist.lua` 改为复用它，一种格式）。
- **原子写**：`<dir>\h2tsave.tmp` 写完后 `.cur → .prev`、`.tmp → .cur`；读取先 `.cur`，校验失败（头、版本、摘要）退到 `.prev`。目录 `config.h2tSaveDir`，默认 `<USERPROFILE>\Hades2Together`（trio 下是包内实例的 profile）。
- **路径守卫**：写入路径含 `Saved Games` 一律拒绝（`Part.pathAllowed`，也比对 `HOMEDRIVE+HOMEPATH\Saved Games`）。
- **恢复**：每个权威进程一次，在第一次席位上下文刷新时读最新的已校验存档，世界与各玩家个人分区摘要逐项校验，`g.GameState` 换为存档的 GameState，接入时取回玩家（`importSave`）。本夜（`run`、`map`）已写进文件但尚未恢复：需要按存档的房间载图（检查点恢复 `tools/dual/reset.lua` 的做法），是下一步，届时把检查点恢复提升进 src 统一用这一份。
- **读回**：`h2tsave status`（`h2tSave saves= seq= bytes= map= world= players=<身份>:<摘要> error= restore= restoreFrom= restoreSeq= dir=`，也在 `status.txt`）、`h2tsave digests`（此刻存的话世界与各玩家的摘要）、`h2tsave now [map]`。
- 根源：引擎存档在测试环境不可用、在发行版会写房主真实存档且只认单玩家——**原版机制不支持**多人个人状态；由权威自己在同一时机写自有存储，不依赖引擎路径。
- **默认关闭**：代码里 `h2tSaveEnabled`/`h2tSaveRestore` 缺省为关，只有产品配置 `src/config.lua` 打开。离线测试用自己的 config 表建权威，原来会在原版 `RequestSave` 处把存档写进用户 profile 的 `Hades2Together`，后面的测试再从中恢复出陈旧的 GameState（合入 p5use 后的全套测试里 seat_context/seat_hero/seat_fields/dialogue_stock 因此失败）。
- **占位玩家不存档**：还没人报出名字的席位（权威启动时的原版单位席、hello 之前）以占位身份 `seat<n>` 运行，原版照常读写它的值，但它不属于任何人：不存档、不算摘要、也不作为新玩家的拷贝来源（`Personal.isPlaceholder`）。第 3 次实机读回里重启后多出 `seat1`/`seat2` 两个玩家，由此发现。
- 测试 `tests/h2t_save.lua`（7 项）：原版 `RequestSave` 触发写入且原版请求照常；保存的摘要 = 当时；不留临时文件、保留上一份；配置没打开时不写也不读；占位玩家不存档；`Saved Games` 路径拒绝；“重启”（新世界）后恢复，世界与两位玩家摘要相等、世界升级与装备回来、只恢复一次；最新文件损坏时用上一份。
- **实机**（`live-perseat.ps1 -Only h2tsave`，视频 key `perseat/h2tsave`）：第 1 次 `perseat-20261202-104748` 世界摘要不符（拿存档后换房、重启后的“此刻”比，改为比存档时刻与恢复时刻）；第 2 次被第 2 套残留录像挡住，未执行；第 3 次 `perseat-h2tsave3`（第 1 套，9cd0091）9 项读回全部通过：换房存档 seq=1、map=F_Combat01，文件的世界摘要 `7ff87a953fd43b17` 与两位玩家摘要等于存档时刻权威的值，目录在包内；`trio stop` + `trio recover` 后从 `.cur` 恢复 seq=1，恢复时世界摘要 = 存档的，各玩家摘要 = 存档的，钱包 11/22，isolation compare 退出码 0。该次录像整段黑屏（录像工具 `notBlack=false`），已报告。第 4 次 `perseat-h2tsave4`（录像修复合入后）11 项读回全部通过，新增两项：存档里没有占位玩家 `seat<n>`、重启后也没有（读回玩家只有 Guest1、Guest2）；世界摘要 `948586175c6a8d41` 存档、恢复一致。录像前 9 秒（前态）与重启后有画面，9–61 秒（换房到重启后重新绑定窗口）黑屏（`blackSpans=[[9,61]]`），已报告。

## 9. 根源判断与待办

- **需求矛盾**：无。D063-3（对白记录世界一份）已被 D068-1 修订为非主线按席，本分区按 D068-1。
- **实现**：个人字段按玩家身份存、与 P4 同一切换点；世界条目随持有者移动（第二段第 5 项，取代转发元表）；没有补丁式特例。
- boss 掉落两席各 +1：p5use run22 实测通过（lead 定为完成）。
- 待办：H2T 存档恢复本夜（按存档房间载图，与检查点恢复统一）。
