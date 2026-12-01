# 每席资源与个人进度：会不会卡住主线（D057 研究）

离线研究，未启动游戏，未改 `src/`。证据来自本机安装的原版脚本
`Hades II/Content/Scripts`（行号即该版本），以及扫描脚本
`tools/research/resource_gates.lua` 的输出。上一任的 `hub_wallet*.lua`、
`crossroads_*.lua` 只作踩坑参考（D050），本文不沿用其设计。

## 0. 结论先行

- **原版的资源 API 只有一个瓶颈**：`ResourceLogic.lua` 的 `AddResource`/`SpendResource(s)`/`HasResource(s)`/
  `GetResourceAmount`，以及直接读写 `GameState.Resources`（代码 40 读 25 写，数据需求路径 66 处）。整张表只被
  `PatchLogic.lua:160` 遍历一次（存档补丁）。所以**按席隔离不需要改原版函数**：在席位上下文（D047）切换时把
  `GameState.Resources`（及 `LifetimeResources*`）这几个表指针换成该席的表即可，与 P4 的“世界表英雄字段随席交换”是同一个机制。
- **个人进度同理**：原版自己在 Chaos 试炼里定义了“一个玩家的配置”——`BountyLogic.lua:513 StoredGameStateInit` /
  `:736 RestorePackagedBountyGameState` 保存并恢复 `PrimaryWeaponName`、`LastWeaponUpgradeName`、`LastAwardTrait`、
  `EquippedFamiliar`、`ShrineUpgrades`、`ActiveShrineBounty`、`MetaUpgradeState` 七个字段。开局
  `RunLogic.lua:481–484` 用这些字段装到 `CurrentRun.Hero`。加上解锁类字段（`WeaponsUnlocked` 等约 18 个），
  约 25 个 GameState 字段随席交换，就能让不同人选不同武器、形态、塔罗、信物、使魔。
- **真正会卡死主线的只有两类**：
  1. **只有一份的剧情钥匙**：`HadesSpearPoints`（哈迪斯之矛，`PresentationBiomeI.lua:1156` 只给一次）和
     `MixerMythic`（止风后的提丰只掉一次，`PresentationBiomeQ.lua:2399 CheckTyphonReward` 用
     `GameState.TyphonDefeatedWithStormStop` 防重复）。若落进某一席钱包而该席离线或不参与，止风/止时永远付不起；
     NPC 对白需求也直接读 `GameState.Resources.HadesSpearPoints`（`NPCData.lua:9923/9976/10611/10656`）。
  2. **世界级咒语的成本分散在多个钱包**：例如止时要 7 个黄道沙（`MixerIBoss`，每次击败克洛诺斯只掉 1 个）。
     没有任何一席单独凑够时，没有合资就推进不了。
  其余主线材料（花草、矿、骨头、灰、灵魂等）都可重复获得，并且大多能在经纪人处用骨头换到，不会永久卡死。
- **推荐规则**（§4）：个人钱包 + 世界库存（剧情钥匙固定入库）+ 世界级购买合资（临时“合资钱包”跑原版购买函数）
  + 席间转移（CLI 与界面同一函数）+ Boss 材料按席各一份掉落。实施规模约 1000 行 Lua 加测试（§6）。

## 1. 资源门槛清单

### 1.1 数字汇总

`resource_gates.lua` 按原版 `Import` 顺序（从 `RoomLogic.lua` 起）加载 472 个数据文件（0 失败），遍历所有
“键全是 `ResourceData` 名、值全是数字”的表。共 1327 张价目/给予表：

| 类别 | 条数 | 键 | 推进什么 | 世界/个人（D047） |
| --- | --- | --- | --- | --- |
| 釜·咒语 `WorldUpgradeScreen_Critical` | 88 | `Cost` | 主线 8、结局（Fates 尾声）3，其余为支线剧情、系统解锁、跑图规则与便利（人工粗分见 §3） | **世界（C）** |
| 釜·可重复配方 `WorldUpgradeScreen_Repeatable` | 7 | `Cost` | 材料合成（暗影 `MixerShadow`、花蜜/仙馔、灰升级点等）、复活伊卡洛斯 | **个人**（合成产物进施法者钱包） |
| 装饰 `CosmeticsShop`（帐篷/营地/酒馆/开局） | 181 | `Cost` | 外观 | 世界（十字路口只有一个） |
| 点唱机曲目 | 53 | `Cost` | 外观 | 世界 |
| 使魔服装 | 30 | `Cost` | 外观 | 个人 |
| 徽章 `BadgeData` | 50 | `ResourceCost` | 外观（头衔） | 个人 |
| 银池·武器 | 5（+法杖免费） | `Cost` | 个人强化 | 个人 |
| 银池·形态（6 武器 ×19 级） | 114 | `Cost` | 个人强化 | 个人 |
| 银池·工具（镐、铲、竿、书及其升级） | 8 | `Cost` | 采集能力；镐、铲在主线路径上 | 个人（见 §5.3） |
| 塔罗：解锁 27 + 升级 2×27 + 卡升级 54 + 容量 15 | 150 | `ResourceCost`/`Cost` | 个人强化 | 个人 |
| 送礼：地下/地表 NPC 245 + 变体 41 + 奥林匹斯 88 | 374 | `Cost` | 关系→剧情；Hecate/Moros/Heracles 的礼物线是尾声前置 | 付款个人，效果世界（关系与对白记录全局） |
| 经纪人交易 `MarketScreen` | 67 | `Cost` | 资源兑换（骨头→银、灰、灵魂、布、礼物材料…） | 个人 |
| 卡戎邮箱 `MailboxScreen` | 5 | `Cost` | 资源兑换（卡戎点） | 个人 |
| 局内商店：消耗品 44 + 特质 15（金币 `Money`） | 59 | `ResourceCosts` | 本局强化 | 个人（本来就是英雄级） |
| 给予表（另有 4 条 `Default*` 模板不计）：试炼奖励 26、采集/挖掘/驱魔/花园 42、消耗品 32、其他 14 | 115 | `AddResources` | 获取来源 | — |

完整行在 `tools/research/resource_costs.tsv`；每个咒语与银池物品的前置在 `resource_prereqs.tsv`。
另外：誓言（`ShrineUpgrades`）不花资源，是本局难度，属世界/本局级；局内交易 `TradeLogic` 与地表商店
`SurfaceShopLogic` 的价格是运行时算的，扫描不到静态价目，二者都只在局内，付款人是使用者。

### 1.2 主线与结局必需的付费项（完整列表）

由前置与 `docs/campaign-route.md` 手工确定，扫描脚本固定这个列表并校验价格（`resource_mainline.tsv`）：

| 阶段 | 项目 | 成本 | 为什么在路径上 |
| --- | --- | --- | --- |
| 主线 | `WorldUpgradeToolsShop` | 摩利 1 | 银池工具页需要它（`WeaponShopData.lua:3783`） |
| 主线 | `ToolPickaxe` | 灰 1 | 挖银 |
| 主线 | `ToolShovel` | 银 8 | 丘脑种子只来自混沌的挖掘点（`HarvestData.lua` `ShovelPointData` Chaos 项） |
| 主线 | `WorldUpgradeGarden` | 摩利 1（且累计获得摩利 ≥6） | 种出 `PlantChaosThalamus` |
| 主线 | `WorldUpgradeMixerShadow`（可重复） | 灵魂 30、灰 30、命运布 3 | 暗影的唯一来源 |
| 主线 | `WorldUpgradeAltRunDoor` | 摩利 3、余烬 `MixerFBoss` 1、暗影 1 | 打开地表通路 |
| 主线 | `WorldUpgradeQuestLog` | 灰 2、银 1、摩利 2 | 命运之书；查看 `QuestUnlockMoros` 是 Moros 前置 |
| 主线 | `WorldUpgradeMorosUnlock` | 命运布 3、颠茄 1 | Moros 入驻，随后 `MorosGrantsSurfacePenaltyCure01` |
| 主线 | `WorldUpgradeSurfacePenaltyCure` | 丘脑 2、颠茄 2、莲花 2、苔藓 2 | 解除地表诅咒 |
| 主线 | `WorldUpgradeStormStop` | **矛之精华 `HadesSpearPoints` 1**、黄道沙 `MixerIBoss` 1、虚空镜 `MixerQBoss` 4 | 止风；止风后提丰掉唯一的 `MixerMythic` |
| 主线 | `WorldUpgradeTimeStop` | 黄道沙 7、**神话材料 `MixerMythic` 1** | 止时 → 真结局 |
| 尾声 | `WorldUpgradeTaverna` | 花蜜 2、大蒜 2（且累计送出花蜜 ≥12） | 酒馆礼物线（`HecateGift08` 需要 `HecateTaverna02`） |
| 尾声 | `WorldUpgradeBathHouse` | 摩利 2、颠茄 2、莲花 2（且累计送出花蜜 ≥6） | `HecateBathHouse02` |
| 尾声 | `ToolFishingRod` | 命运布 2、青铜 1 | 钓鱼点前置 |
| 尾声 | `WorldUpgradeFishingPoint` | 香蒲 2、浮木 4（且累计送出花蜜 ≥12） | `HecateFishing02` |
| 尾声 | 礼物线 | Hecate：`GiftPoints` ×6、`SuperGiftPoints` ×4、`GiftPointsRare` ×2、`GiftPointsEpic` ×2；Moros：`GiftPoints` ×6、`SuperGiftPoints` ×5；Heracles：`GiftPoints` ×3（花蜜 = `GiftPoints`，仙馔 = `SuperGiftPoints`） | `NPCData_Hecate/Moros/Heracles.lua` 的 `GiftTextLineSets` |

主线合计（不含礼物）：`HadesSpearPoints 1, MixerMythic 1, MixerIBoss 8, MixerQBoss 4, MixerFBoss 1, MixerShadow 1,
MemPointsCommon 30, MetaCardPointsCommon 33, MetaFabric 6, OreFSilver 9, PlantFMoly 7, PlantFNightshade 3,
PlantGLotus 2, PlantNMoss 2, PlantChaosThalamus 2`。尾声另加：花蜜 2、命运布 2、青铜 1、摩利 2、颠茄 2、香蒲 2、
莲花 2、大蒜 2、浮木 4，外加上面的礼物。

文字门槛（对白、遭遇）不花资源，不在本表；它们由唯一的原版世界推进（D025）。

## 2. 主线资源的获取方式

| 资源 | 来源（原版） | 谁得到 | 能否每人一份 | 稀缺性 |
| --- | --- | --- | --- | --- |
| `HadesSpearPoints` | 床/矛的剧情演出 `UseHadesSpearPresentation`（`PresentationBiomeI.lua:1156` `ResourceGiftedPresentation`） | 交互者 | 否：剧情只演一次 | **唯一** |
| `MixerMythic` | 止风后首次击败提丰，`CheckTyphonReward` 生成 `MixerMythicDrop`（`CanDuplicate=false`），随后置 `TyphonDefeatedWithStormStop` | 拾取者 | 现在不能（消耗品无分席份额，`docs/room-rewards.md`） | **唯一** |
| `MixerIBoss`/`MixerQBoss`/`MixerFBoss` 等 Boss 材料 | Boss 房 `ForcedReward = "Mixer?BossDrop"`（`RoomDataF/G/H/I/N/O/P/Q.lua`），每次击杀 1 个 | 拾取者 | 现在不能；可扩展 `stock_reward.lua` 的“每席一份机会” | 可重复，但每局每 Boss 只 1 个；止时+止风共需 8 沙 |
| `MixerShadow` | 釜配方 `WorldUpgradeMixerShadow`（可重复） | 施法者 | 每人可自己合成 | 可重复 |
| 灵魂 `MemPointsCommon`、灰 `MetaCardPointsCommon`、骨头 `MetaCurrency` | 局内房间奖励、试炼、邮箱、经纪人 | 拾取/购买者 | 房间奖励目前无分席份额 | 丰富；经纪人可用骨头换灰（15:1）、灵魂（30:5）、布（60:1）、银（10:1） |
| 命运布 `MetaFabric` | 守卫/任务奖励、经纪人 | 拾取者 | 同上 | 中等，可兑换 |
| 摩利/颠茄/莲花/苔藓/香蒲… | 采集点 `UseHarvestPoint`（不用工具）、花园 | 采集者 | 每个采集点 1 份 | 丰富 |
| 丘脑 `PlantChaosThalamus` | 混沌挖掘点出种子（需铲子）→ 花园种植（`GardenData.lua:304`，每种子出 2） | 挖掘者/收获者 | 花园地块是世界共享的 | 稀少（混沌房 + 1/4 权重） |
| `GiftPoints`/`SuperGiftPoints`/`GiftPointsRare`/`GiftPointsEpic` | 局内奖励、经纪人（`SuperGiftPoints` 需酒馆、`GiftPointsRare` 需浴场、`GiftPointsEpic` 需钓鱼点已建，`MarketData.lua:239–279`） | 拾取/购买者 | — | 可兑换 |

**单席可能永远凑不够 / 只有一份的情况**：
1. `HadesSpearPoints`、`MixerMythic`：只有一份。拿到的人离线或不愿意，就卡死。
2. 黄道沙 8、虚空镜 4：可重复，但若每次掉落随机落到不同席位，没有合资时可能长时间没人凑够（不是永久，但体验上就是“被钱卡住”）。
3. 世界咒语的“累计获得”门槛（如花园要求 `LifetimeResourcesGained.PlantFMoly >= 6`，共 362 条
   `LifetimeResourcesGained` 需求路径）：若按席统计，揭示条件会随“谁打开釜”而变，需要团队合计视图（§4 R5）。
4. 剧情演出里的 `StoryReset`（`StoryResetLogic.lua:182–185`）把黄道沙、虚空镜放进 `ResourcesInEscrow`，
   结束后 `HubPresentation.lua:5666–5673` 归还——这是世界操作，必须作用于世界库存或所有钱包。

## 3. 世界级与个人级

按 D047：**A（主语）**按席自动隔离；**C（全局）**需要规则。资源和个人进度原版都放在 `GameState`（C 位置），
但读写它们的场景绝大多数是“某个玩家在操作”：

- **个人（A 语义）**：银池武器/形态/工具、塔罗全部、信物等级与选择、使魔及其升级/服装、徽章、经纪人与邮箱兑换、
  釜里的 7 个可重复配方、局内商店、送礼的**付款**。
- **世界（C 语义）**：88 个关键咒语（剧情、系统、跑图规则、便利），装饰与点唱机，誓言（本局难度），
  送礼的**效果**（`TextLinesRecord`、`GiftRecord`、信物是否解锁由关系决定），花园地块，剧情钥匙。

## 4. 设计建议

### 4.1 推荐规则

- **R1 个人钱包。** 每席一份 `Resources`、`LifetimeResourcesGained/Spent`、`ResourcesViewed`、
  `UnviewedLastResourceGained`。席位上下文切换时，把 `GameState` 上这几个字段指向该席的表（指针交换，与 P4
  同一处实现）。所有原版个人购买（银池、塔罗、经纪人、邮箱、配方、徽章、局内商店、送礼付款）在交互者的上下文里
  原样运行，自动从本席扣款；采集、拾取、任务兑换自动进交互者钱包。原版函数一行不改。
- **R2 世界库存。** 一张世界表放“剧情钥匙”：`HadesSpearPoints`、`MixerMythic`（清单可扩展）。各席钱包表带
  元表，这些键的读写转发到世界表，因此任何席位、任何上下文看到的都是同一份；对白需求
  `{"GameState","Resources","HadesSpearPoints"}` 也照常成立。`StoryReset` 的托管也只作用于世界库存与各钱包的同名键。
- **R3 世界级购买合资。** 釜关键咒语、装饰、点唱机由任一在线席位发起。权威计算付款方案后，组一张**临时合资钱包**
  （世界库存 + 各出资席的出资额），在合资上下文里调用原版 `HandleGhostAdminPurchase`/`HandleCosmeticShopPurchase`
  （`GhostAdminLogic.lua:477`、`CosmeticsLogic.lua:276`）；原版的 `HasResources` 与 `SpendResource` 都作用于这张表。
  返回后把剩余额按出资比例退回各席，`LifetimeResourcesSpent` 按实付计入各席。默认分摊：每种资源先用世界库存，
  再在愿意出资的席位间平摊，付不起的部分由余额多的席位补足；出资者可以手动改成全额代付。
- **R4 发起与确认。** 主线咒语（§1.2 的“主线”行）、改变跑图规则的咒语走 D057 主线投票：在线全员确认后执行，
  30 秒无响应视同弃权，不阻塞。其他世界购买只需**出资人**确认：只花自己钱的人可以直接买，不需要投票。
  原则：任何人的资源都只在本人确认后才动；离线席位不出资（D022）。
- **R5 团队视图。** 釜/装饰界面的条件检查（揭示与可买）在世界上下文里求值，`LifetimeResources*` 绑定为在线
  与离线全部席位的**合计只读视图**，`Resources` 绑定为“世界库存 + 在线席位合计”。这样揭示条件不因谁打开而变，
  “够不够买”也表示团队能否合资。个人界面（银池、塔罗、经纪人）用本席视图。
- **R6 席间转移。** `wallet give <toSeat> <resource> <n>`：只能转自己的，目标可以是离线席位或世界库存；
  CLI 和界面调用同一个函数（D037）。这是最后的兜底：任何可流通的资源都能被集中。
- **R7 Boss 材料与房间资源按席各一份。** 把 `stock_reward.lua` 的“每席一份机会”扩展到 `UseConsumableItem`
  的资源类消耗品（`Mixer?BossDrop`、骨头/灰/灵魂掉落）：首次观察时给每个参与席一份，按 D022 保留断线席位的份额。
  这让每个人的收入与原版单人一致，原版单人经济已保证不卡死。`MixerMythicDrop` 例外，直接入世界库存（R2）。

### 4.2 做法比较

| 做法 | 防卡死 | 代价 | 结论 |
| --- | --- | --- | --- |
| 只合资（R3） | 解决“分散在多个钱包”；不解决唯一钥匙在离线席位 | 中 | 必要，不充分 |
| 只转移（R6） | 依赖持有人在线且愿意 | 小 | 必要的兜底 |
| 主线物品掉落时每席一份（R7） | 解决可重复材料的凑数问题；唯一钥匙若每席一份会出现“多份 Mythic”，原版只用 1 份，无害但不一致 | 中 | 用于 Boss 材料与房间资源 |
| 共同库存（R2） | 彻底解决唯一钥匙 | 小 | 只用于剧情钥匙 |
| 投票（R4） | 不防卡死，防“别人花我的钱” | 已有 D039/D057 投票 | 只用于主线咒语 |

推荐组合：R1 + R2 + R3 + R4 + R6，R7 随 P2 奖励工作一起做。

### 4.3 隔离规模与席位上下文

- 资源代码面：API 调用 153 处（`AddResource` 43、`HasResources` 46、`GetResourceAmount` 17、`SpendResource(s)` 28、
  `HasResource` 13、`HasResourceCost` 6），直接字段访问 `Resources` 65、`LifetimeResources*` 20、
  `ResourcesInEscrow` 10；需求路径 `Resources` 66、`LifetimeResourcesGained` 362、`LifetimeResourcesSpent` 57。
  明细在 `resource_access.tsv`。指针交换下这些都不用改。
- 需要特殊处理的只有：世界界面（R5 视图，挂在打开 GhostAdmin/Cosmetics/MusicPlayer 屏幕的入口）、
  合资购买（R3）、`PatchLogic.lua:154–160` 读档补丁（对每份钱包各跑一次）、`StoryReset` 托管、存档（C 入口
  `Save` 之前把 `GameState` 字段还原成首席的表，其他席写入 H2T 命名空间）。
- 关系：这不是新机制，而是 P4 字段交换表里加约 30 个 `GameState` 字段；切换成本是每次几十次表赋值。
  C/A 边界路由只在上面 5 处。

## 5. 每席个人进度（范围扩展）

### 5.1 原版里的个人进度字段与函数

| 内容 | GameState 字段 | 写入函数（原版） | 开局如何作用到英雄 |
| --- | --- | --- | --- |
| 武器解锁与选择 | `WeaponsUnlocked`（武器、形态、工具共用一张表）、`WeaponsTouched`、`PrimaryWeaponName` | `WeaponShopLogic.lua:515`（银池购买）、`CombatLogic.lua:4711 EquipPlayerWeapon`（武器架） | 开局装 `PrimaryWeaponName` |
| 形态选择 | `LastWeaponUpgradeName[weapon]` | `WeaponShopLogic.lua:550`、`WeaponUpgradeLogic.lua:259` | `RunLogic.lua:483 EquipWeaponUpgrade(CurrentRun.Hero)` |
| 塔罗 | `MetaUpgradeState`（每张卡 Unlocked/Equipped/Level）、`MetaUpgradeCardLayout`、`CurrentMetaUpgradeLayout`、`MetaUpgradeLimitLevel`、`SavedMetaUpgradeLayouts` 等 | `MetaUpgradeCardScreenLogic.lua:1010–1121`、`MetaUpgradeCardUpgradeScreenLogic.lua:165` | `RunLogic.lua:484 EquipMetaUpgrades(CurrentRun.Hero)` |
| 信物 | `LastAwardTrait`（选择）、`KeepsakeChambers`（等级进度）、`SaveFirstKeepsakeName`、`NewKeepsakeItem`；是否解锁由礼物线（世界关系）决定 | `KeepsakeLogic.lua:1308 KeepsakeScreenClose`、`:1357` | `RunLogic.lua:481 EquipKeepsake(CurrentRun.Hero, GameState.LastAwardTrait)` |
| 使魔 | `FamiliarsUnlocked`、`EquippedFamiliar`、`FamiliarUpgrades`、`FamiliarCostumes`、`FamiliarStatus` | `FamiliarPresentation.lua:112`（招募）、`FamiliarLogic.lua:165/248`、`FamiliarShopLogic.lua:301`、`FamiliarCostumeLogic.lua:231` | `RunLogic.lua:482 EquipFamiliar({Unit = CurrentRun.Hero})` |
| 外观 | `BadgeRank`（个人）；装饰 `WorldUpgradesAdded[Cosmetic_*]`、曲目（世界） | `BadgeLogic.lua`、`CosmeticsLogic.lua` | — |
| 誓言 | `ShrineUpgrades`、`ActiveShrineBounty` | 誓言台 | 本局难度：建议世界/本局级（投票），不随席 |

访问量（`resource_access.tsv`）：代码里 loadout 字段约 300 处、解锁字段约 190 处；数据需求路径
`MetaUpgradeState` 369、`WeaponsUnlocked` 362、`EquippedFamiliar` 140、`FamiliarsUnlocked` 72、`FamiliarUpgrades` 70、
`BadgeRank` 59、`LastWeaponUpgradeName` 48。

### 5.2 怎么按席隔离

这些字段在 C 的位置，但几乎都在“某个玩家操作”或“某个英雄开局”时读写：武器架、塔罗台、信物柜、使魔都是
`OnUsed` 交互，主语就是交互者；`RunLogic.lua:481–484` 的四个 Equip 调用已经带英雄参数，P2 正在让访客英雄在
本席上下文里跑原版开局初始化。所以和钱包一样：**席位上下文切换时交换这约 25 个字段**，原版函数不改，
每席的选择自然装到自己的英雄上。原版在 Chaos 试炼里已经整组保存/恢复其中 7 个（`BountyLogic.lua:513/736`），
说明原版代码能承受这些字段整组换掉。

例外与注意：
- 剧情对白偶尔检查个人字段（如是否拥有某武器、装备哪个使魔）。这些在世界上下文（首席/发起者）求值，只影响台词变体，可接受。
- Chaos 试炼本身会改写并恢复这些字段，需要在发起席位的上下文中进行。
- 存档：`Save` 前还原首席的字段，其他席写入 H2T 命名空间（与钱包同一处）。

### 5.3 世界与个人的边界（需要用户确认）

- 工具与武器共用 `WeaponsUnlocked`。建议工具也按个人（谁买了谁能挖）；但世界咒语的前置也会检查它（`WorldUpgradeResourceFinder`
  需要 `ToolPickaxe`，`WorldUpgradeHarvestUpgrade` 需要四种工具）——在世界视图里应解释为“任一席拥有”。
- 信物是否可用由世界关系决定（全队共享），等级（`KeepsakeChambers`）和选择是个人的。
- 使魔的招募（`FamiliarsUnlocked`）：原版是世界里一次招募。建议世界剧情解锁后，每席各自招募/选择。

### 5.4 存在哪里

| | (a) 权威端为每席保存 | (b) 玩家自带进度档入会 |
| --- | --- | --- |
| 与 D025（世界唯一） | 一致：个人进度长在这个世界里 | 冲突：自带档里由别的世界剧情解锁的东西（信物、使魔、部分形态）被带进本世界 |
| 与 D022（断线保席） | 直接：席位数据就在权威手里 | 需要在断线期间保留一份拷贝，重连时比对版本 |
| 跨主机 | 进度属于房主的世界，换房主不带走 | 跟随玩家 |
| 实现 | 小：H2T 命名空间里每席一份，按玩家身份索引 | 大：导入/导出、版本、校验、冲突合并；上一任 `crossroads_profile.lua` 需私有启动环境、名单、epoch 等，复杂度可见一斑 |
| 作弊 | 无 | 朋友间可接受，但需校验 |

建议先做 (a)，按玩家身份（不是座位号）索引，同一玩家下次进同一世界取回自己的进度；以后若需要，可加只导入
“纯个人部分”（武器/形态/塔罗/徽章）的 (b) 精简版。

### 5.5 与资源合并

个人消费（武器、形态、塔罗、使魔、徽章、兑换、配方）从本席钱包扣；世界消费（关键咒语、装饰、曲目）走 R3 合资；
剧情钥匙在世界库存。两者用同一个上下文交换机制，不需要第二套。

## 6. 风险与兜底

| 场景 | 风险 | 兜底 |
| --- | --- | --- |
| 唯一钥匙被离线席位拿走 | 止风/止时永远付不起 | R2：钥匙固定入世界库存，拾取者不影响 |
| 只剩一人在线 | 要一人付世界咒语 | R7 下收入与原版单人一致，原版价格就是按单人设计的；R5 视图允许用世界库存；离线者的钱包不动 |
| 掉线玩家（D022） | 钱包冻结 | 保留不动，重连取回；本人在线时可以转给他人；不允许他人动用 |
| 中途加入 | 新玩家钱包为空、个人进度为零 | 世界进度共享，不影响主线；是否给起始资源/进度由用户定 |
| 多人凑数（黄道沙 8） | 每人都不够 | R3 合资 + R6 转移 + R7 每席一份掉落 |
| 世界咒语揭示条件按席 | 打开釜的人不同，看到的不同 | R5 团队合计视图 |
| 花园共享地块 | 种的人和收的人不同 | 收获进收获者钱包；需要时转移 |
| `StoryReset` | 托管只读当前绑定的钱包 | 在世界上下文对世界库存和每个钱包分别托管 |
| 存档 | 席位表被写进原版存档字段 | `Save` 是 C 入口，先还原首席字段再存，其他席存 H2T 命名空间 |
| 上一任的坑（D050 参考） | `hub_wallet` 首席用原版表、访客用旁表，不对称；访客购买在首席英雄上跑原版函数（送礼冻结首席，`hub_wallet_gift.lua:146`） | 本方案所有席对称，原版函数在交互者上下文里跑 |

## 7. 实施规模估计

| 模块 | 估计 |
| --- | --- |
| 字段交换表（钱包 6 + loadout 7 + 解锁 ~18）接入 P4 交换 | ~120 行 |
| 每席存储、按玩家身份索引、存档前还原、读档补丁逐钱包 | ~180 行 |
| 世界库存与钥匙转发元表、团队合计视图 | ~120 行 |
| 合资钱包、分摊算法、退款与 Lifetime 记账 | ~200 行 |
| 投票接入（复用 D039/D057）、出资确认 | ~100 行 |
| CLI/界面：`wallet show/give`、`buy --fund` | ~120 行 |
| 资源类消耗品每席一份（扩展 `stock_reward.lua`） | ~150 行 |
| 离线测试（指针交换、合资、钥匙、断线、读档） | ~400 行 |

合计约 1000 行产品代码与 400 行测试，依赖 P2（席位英雄完整初始化）与 P4（字段交换）。

## 8. 需要用户决定的问题

1. 剧情钥匙（矛之精华、神话材料）是否直接进世界库存，不进任何人钱包？（推荐：是）
2. 世界级购买：主线咒语走全员投票，其他世界购买只需出资人确认——是否同意？默认分摊用“平摊、不够的由余额多者补”还是“发起人先付”？
3. Boss 材料和房间资源是否每席各一份（收入与单人原版一致）？
4. 个人进度是否跨会话保存？跟随玩家身份存在房主世界里（方案 a），还是玩家自带（方案 b）？
5. 中途加入的新玩家：钱包与个人进度从零开始，还是给一份起始包（例如已解锁的武器）？
6. 工具（镐、铲、竿、书）算个人还是世界？使魔招募算个人还是世界？
7. 誓言（难度）是否按本局全队统一？

## 复跑

```powershell
texlua tools/research/resource_gates.lua "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts" tools/research
```

输出：`resource_costs.tsv`、`resource_prereqs.tsv`、`resource_closure.tsv`、`resource_mainline.tsv`、
`resource_mentions.tsv`、`resource_access.tsv`，汇总打印到标准输出。约 15 秒。
