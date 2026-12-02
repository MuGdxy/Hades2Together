# 十字路口两张图分处两席：调研（只调研，未实现）

lead 的问题（2026-12-02）：十字路口里非战斗换图（`Hub_Main`↔`Hub_PreRun`）不同步、不投票后，两席可能分处两张图，而引擎一个进程只载一张图。本文回答三件事：两张图上需要权威执行的交互；它们的原版逻辑是否依赖图里的单位（权威没载该图时能否只按数据执行）；访客本地载另一张 Hub 图做呈现是否可行。

事实来源：本机 Steam v1.143476 原版脚本（`Content/Scripts`）。对象清单由 `HubRoomData.<图>.ObstacleData` 的 `OnUsedFunctionName` 取出，NPC 由 `DeathLoopData.lua` 两张图的段落（`Hub_Main` 12–5474 行、`Hub_PreRun` 5475–8929 行）统计。

## 1. 两张图上的交互

| 图 | 交互 | 原版入口 |
| --- | --- | --- |
| Hub_Main | NPC 对话、送礼（赫卡忒、奥德修斯、朵拉、涅墨西斯、莫洛斯、伊卡洛斯、厄里斯、塞勒涅、阿尔忒弥斯、许普诺斯、卡戎；有搭档对话） | `UseNPC`（InteractLogic.lua:61） |
| Hub_Main | 釜（咒语购买、烹饪完成） | `UseGhostAdmin` 558175 → `OpenGhostAdminScreen` → `HandleGhostAdminPurchase`（GhostAdminLogic.lua:1、477） |
| Hub_Main | 掮客、邮箱、命运之书、本夜记录/统计/音乐、化妆品店、梦境证书 | `UseMarketObject` 558096、`UseMailboxObject` 583652、`UseQuestLog`、`UseRunHistoryScreenObject` 589466、`UseGameStatsScreenObject` 589467、`UseMusicPlayerScreenObject` 738510、`UseCosmeticsShop`、`UseDreamCertificate` |
| Hub_Main | 花园地块、钓鱼点、采集点、宠物、水族箱、雕塑 | `UseGardenPlot`、`UseFishingPoint`、`UseHarvestPoint`、`UseCrossroadsPet01` 558710、`UseAquariumPresentation` 738444、`UseSunMoonTimeSculpture` 800527 |
| Hub_Main | 去 Hub_PreRun 的门 | `DeathAreaSwitchRoom` 391697 |
| Hub_PreRun | 出发门：冥界、地表、梦境；锁着的地表门 | `UseEscapeDoor` 420947、555784，`UseDreamRunDoor` 780651，`LockedSurfaceRunPresentation` 558268 |
| Hub_PreRun | 武器架（换武器、开面相界面） | `UseWeaponKit`（InteractLogic.lua:2，武器架由 WeaponShopLogic 在图上生成） |
| Hub_PreRun | 武器商店、誓约、塔罗祭坛、信物架、使魔、挑战石 | `UseWeaponShop` 558210、`UseShrineObject` 589694、`OpenMetaUpgradeCardScreen` 589766、`UseKeepsakeRack`、`UseFamiliar`、`UseBountyBoard` |
| Hub_PreRun | 斯凯利（NPC，训练假人）、偶尔赫卡忒/朵拉；雕像、星罐 | `UseNPC`、`UseZagreusStatue` 780532、`UseHypnosStatue` 780706、`UseStarJar` 780712 |
| Hub_PreRun | 回 Hub_Main 的门 | `DeathAreaSwitchRoom` 421119（`PreLoadFunctionName = ClearPreRunUpgrades`） |

## 2. 原版逻辑是否依赖图里的单位

| 类 | 交互 | 依赖 | 权威没载该图时能否按数据执行 |
| --- | --- | --- | --- |
| A NPC | 对话、送礼、搭档对话 | NPC 是图里预放的单位，由图的房间事件 `ActivatePrePlaced` 激活，激活时挑好 `NextInteractLines` 并配对搭档（EventLogic.lua:75–246）；`UseNPC` 读单位表的 `NextInteractLines`，扫 `ActiveEnemies` 找搭档，对使用者与 NPC 的 id 调 `AngleTowardTarget`；`PlayTextLines` 以 NPC 单位为说话源（头像、语音、动画） | **不能**。数据部分（`TextLinesRecord`、送礼记录）本身是数据，但“说哪一句”取决于单位激活时的选择与同图搭档，演出全部指向单位 id。不载图就要自己造 NPC 表、绕过原版激活，这不是原版路径 |
| B 界面 + 数据 | 釜、掮客、邮箱、命运之书、记录界面、化妆品店、武器商店、誓约、塔罗、信物架、挑战石 | 交互打开一个原版界面，购买/装备是数据函数；但界面锚在图上的对象（`OpenGhostAdminScreen` 对 `OpenedFrom.ObjectId` 调 `LockCamera`，购买演出 `CauldronResourceSpendPresentation` 指向釜），部分数据以图对象 id 为键（`GameState.CookStatus[558175]`，GhostAdminLogic.lua:46） | **数据部分大多可以**（id 是图里固定的常数，键不需要图在内存里）；界面与演出要对象在场。可行的形态是：界面在该席自己的窗口里呈现（D041/D065），权威只执行数据函数，不调界面函数 |
| C 英雄单位 | 武器架、使魔 | `EquipPlayerWeapon` 对英雄单位 `EquipWeapon` 并写 `MapState.EquippedWeapons`（CombatLogic.lua:4711–4740）；武器架、使魔本身是图上生成的单位 | **不能**：该席英雄要在权威的图里才有单位可装备 |
| D 图上对象状态 | 花园、钓鱼、采集 | 花园以地块对象 id 为键（`GameState.GardenPlots[id]`），收获有演出；钓鱼是引擎驱动的小游戏；采集生成掉落物 | 花园的记录是数据，但种植开背包界面、收获演出指向地块；钓鱼、采集**不能** |
| E 换图 | 出发门、Hub 内门 | `StartOver`/`DeathAreaSwitchRoom` 最后都 `LoadMap` | 出发门开新一夜，所有席都要到新图（权威必须换图）；Hub 内门就是本问题本身 |

## 3. 访客本地载另一张 Hub 图

- **静态呈现可行**：访客已经会自己载图（`Gate.follow` 用最小房间记录调原版 `LoadMap`），Hub 加载路径已在门禁里（拒绝 Hub 的 `OnLoadEvents`，自己做 `Gate.startRoom` 的 Hub 分支，`hack/guest_gate.lua`）。访客载 `Hub_PreRun` 而权威在 `Hub_Main`，资源本地都有，地图美术与预放对象（`obstacleLook`）能显示。
- **动态内容没有来源**：图上的 NPC、斯凯利、武器架、使魔、釜的状态都来自权威快照，而权威没载那张图，快照里没有这些实体；访客看到的是一张空的静态图。
- **本席英雄没有权威单位**：D040 下访客的移动由权威的该席单位决定（本席预测对账权威位置）。权威不能在没载的图里放一个单位，所以访客在另一张图里的移动无从校验，也没有碰撞与交互的权威结果。要成立，就得在非战斗图里改为访客自己说了算（与 D040 冲突，需用户决定），或者引擎能同时载两张图（原生层，原版不支持）。

## 结论

根源属第 (2) 类：引擎一个进程只载一张图，原版交互（A、C、D 类）都依赖图里的单位。可选方向（交给 lead/用户定）：

1. **Hub 内换图也带上全员**，但不投票、不集合：任一席用 Hub 内门，权威直接换图，所有席跟随（与战斗房出门不同，没有确认与 30 秒；只是图跟着走）。实现最简单，所有交互都按原版在同一张图上执行。
2. **允许分处两图，权威留在一张图**（例如先到者或多数所在），另一张图的席只能用 B 类“界面 + 数据”交互（权威调数据函数、界面在该席窗口），A、C、D 类在回到同图前不可用；访客那边是静态图，本席移动要改为非权威（需用户决定是否放宽 D040）。
3. 引擎层多图（原生改动）：成本最高，原版不支持，不建议。
