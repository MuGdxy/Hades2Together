# D096 客机原版战斗 HUD 与侧边栏全量审计（`Content/Scripts/HUDLogic.lua`）

> 架构原则：**逻辑最小同步 + 视觉回归原版原生执行**。不重造假 HUD，而是消除客机绕过 `StartOver` / `StartRoom` 造成的脏全局状态，让原版 `HUDLogic.lua` 在严格满足 D040（零持久化、零平台调用、零本地玩法副作用）的前提下自行绘制侧边栏与全部战斗 HUD。

---

## 一、客机侧边栏缺失与战斗 HUD 异常的根因清单

| # | 根因 | 原版位置 | H2T 位置 | 症状与影响 |
|---|---|---|---|---|
| 1 | **`CurrentHubRoom` 脏残留** | `DeathLoopLogic.lua:570`（`StartOver` 清 `CurrentHubRoom = nil`）；`HUDLogic.lua:955, 966, 1861, 1880, 1888` | `client/hub_local.lua:569, 579`、`hack/guest_gate.lua:343, 1045` | 客机离开十字路本地模式走 `Gate.follow` 直接 `LoadMap`，跳过 `StartOver`，`g.CurrentHubRoom` 仍残留 `Hub_Main`/`Hub_PreRun`。原版 `ShowTraitUI` 检查 `args.ForceShow or CurrentHubRoom == nil` 为假，整条左侧 5 槽位图标（攻/特/阵/冲/魔）与 `HUDScreen.SlottedTraitComponents` 全部隐藏；`UpdateTraitSummary` 同步隐藏左上祝福总数/阿卡纳/恐惧/悬赏标识。 |
| 2 | **`CurrentRun.Hero.IsDead` 脏残留** | `RoomLogic.lua:1089`、`HUDLogic.lua:160, 189, 1575, 1679` | `hack/guest_gate.lua:343` | 十字路本地模式沿用局末 `Hero.IsDead = true`。客机直接 `Gate.follow` 进地牢房时 `IsDead` 未清零，导致 `RecreateLifePips` / `UpdateLifePips` 误走死亡分支、`UpdateTimerDependentTraits` 跳过。 |
| 3 | **`own_config` 变更未刷新原版 HUD** | `HUDLogic.lua:7, 915, 1841` | `hack/own_config.lua:58-108` | `own_config` 同步武器与祝福变更后仅调用 `AddTraitToHero` / `RemoveTraitData`，未通过 `g.thread(g.ShowCombatUI, "AutoHide", ...)` 唤醒并重绘 `ShowTraitUI` / `UpdateTraitSummary` / 武器槽（在站立触发 `AutoHide` 隐藏后尤为明显）。 |
| 4 | **部分槽位被整体排除** | `HUDData.lua:92-108`、`TraitData_Keepsake.lua`、`TraitData_Spell.lua`、`TraitData_*.lua` | `gameplay/seat_config.lua:137, 142` | `Mana`、`Keepsake`、`Spell` 槽位与 `TimedBuffKeepsake`、`ChaosTimeCurse` 原先为防本地副作用被整体排除，客机拿到回魔祝福、信物或降月后左侧栏/左下栏不显示。 |
| 5 | **跨房 `DoPatches()` 复活被剥离字段** | `PatchLogic.lua:1175-1180, 1265-1277` | `hack/guest_gate.lua:1045`、`gameplay/seat_config.lua:174` | 原版 `OnPreThingCreation` -> `DoPatches()` 会比对 `TraitData[trait.Name]`：凡本地副本删掉的键（如 `SetupFunction`）不在 `PatchIgnoreTraitKeys` 内，跨房时会被 `DoPatches` 整条移除并以原始无过滤 `TraitData`（甚至 `FromLootOnUpdate = true`）重加，导致被剥离的本地刷怪/定时器回调在切房后复活。 |
| 6 | **降月 HUD 依赖字段缺失与本地充能** | `SpellPresentation.lua:141-143`、`SpellLogic.lua:207, 306-311`、`HUDLogic.lua:1556` | `hack/guest_gate.lua:343`、`hack/own_config.lua` | `CreateSpellHUD` 与 `UpdateSpellActiveStatus` 读取 `trait.PreEquipWeapons[1]` 与 `CurrentRun.SpellCharge`（缺省 `nil` 会触发空值算术报错）；`TraitUIActivateTraits` 读取 `SpellPotionTrait.RemainingUses <= 0`。若 `PreEquipWeapons` 在 `AddTraitToHero` 时存在会被 `EquipReferencedWeapons` 真正装备降月武器。 |
| 7 | **金币与重随未接入原版右下栏** | `HUDLogic.lua:58-65, 442-497` | `client/wallet_hud.lua` | `snap2.own.wal.r.Money` 已下发给客机，但仅画在自定义 `walletHud` 文本行，未驱动原版 `HUDScreen.Components.MoneyIcon` 显示。 |

---

## 二、原版 `Content/Scripts/HUDLogic.lua` 全量逐项审计

| 模块 | 原版入口函数与行号 | 原版依赖的全局/英雄状态 | 客机方案与状态 | D040 安全性 |
|---|---|---|---|---|
| **总控门控与自动隐藏** | `ShowCombatUI` (7-48)、`HideCombatUI` (114-142)、`UnblockCombatUI` (1-5)、`HideAfterDelay` (97-112) | `MapState.CombatUIHide`、`ConfigOptionCache.ShowUIAnimations`、`SessionMapState.WeaponsDisabled`、`ShowingCombatUI`、`HUDScreen` | **原生启用**：`Gate.startRoom` 进地牢房时清 `CurrentHubRoom = nil`、`PreviousDeathAreaRoom = nil`、`Hero.IsDead = false`、`MapState.CombatUIHide = {}`、`SessionMapState.WeaponsDisabled = nil`（非 `BlockCombat` 房）、`SessionMapState.BlockSpellCharge = true`、`CurrentRun.SpellCharge = 0`，并调用 `ShowCombatUI`。`own_config` 变更后通过 `g.thread(g.ShowCombatUI, "AutoHide", { IgnoreLifePips = g.ShowingCombatUI == true })` 安全刷新（注意 `UpdateTraitSummary` 和 `UpdateHealthUI` 含 `wait`/`waitUnmodified`，必须走 `g.thread`）。 | 仅 UI 显示，零持久化/零平台/零本地玩法写入。 |
| **血条与死里逃生格** | `ShowHealthUI` (290-330)、`UpdateHealthUI` (332-416)、`HideHealthUI` (418-428)、`RecreateLifePips` (150-182)、`UpdateLifePips` (184-265) | `CurrentRun.Hero.Health`、`MaxHealth`、`HealthBuffer`、`IsDead`、`LastStands`、`MaxLastStands`、`HUDScreen.Components.Health*` | **原生启用**：`Own.applyHud` -> `Game:ApplyOwnHud` 实时同步 `hud[seat].hp/mhp` 并 `thread(UpdateHealthUI)`；清除 `Hero.IsDead` 脏值后 `RecreateLifePips` 恢复活体分支。`HealthBuffer` 与 `LastStands` 当前未进 `snap2.hud` 线协议，后续如需可在不破兼容性下扩展可选字段。 | 本地英雄无敌且 `DamageHero` 被门禁拒绝，纯展示。 |
| **蓝条（法力槽）** | `ShowManaMeter` (844-865)、`HideManaMeter` (867-875)、`UpdateManaMeterUI` (878-880)、`UpdateManaMeterUIReal` (882-913) | `CurrentRun.Hero.Mana`、`MaxMana`、`ReserveManaSources`、`UIScriptsDeferred.ManaMeterDirty`、`HUDScreen.Components.ManaMeter*` | **原生启用**：`Game:ApplyOwnHud` 同步 `hud[seat].mp/mmp` 并调用 `UpdateManaMeterUI()`，由引擎 `DeferredUIScripts` 原生刷新。 | 纯展示；权威 `hud[seat].mp` 为唯一真相。 |
| **左侧 5 核心祝福槽** | `ShowTraitUI` (915-988)、`HUDShowTrait` (990-1021)、`TraitUIAdd` (1023-1101)、`TraitUIRemove` (1732-1788)、`HideTraitUI` (1790-1839) | `CurrentHubRoom == nil`、`HUDScreen.SlottedTraitOrder`（`Aspect`/`Familiar`/`Melee`/`Secondary`/`Ranged`/`Rush`/`Mana`）、`HUDScreen.Components.Attack/Special/Cast/Dash/ManaSlotIcon`、`CurrentRun.Hero.Traits` | **原生补齐**：清 `CurrentHubRoom = nil` 解锁 5 槽位背景与 `SlottedTraitComponents`；`Mana` 槽位以纯展示形态加入本地英雄；`own_config` 批量同步（`SkipAddToHUD = true` + 变更后统一 `ShowCombatUI`）消除重复叠层/孤儿图标；`Gate.follow`/`Gate.startRoom` 跨房安全暂存与恢复已净化 `H2TLocalSafe` 祝福，避免 `DoPatches` 还原危险字段。 | 见第三节逐槽位零副作用证明。 |
| **左下活跃祝福栏（信物/降月/消耗次数）** | `ShowTraitUI` (933-963)、`TraitUIAdd` (1047-1051)、`TraitUICreateText` (1173-1453)、`TraitUIActivateTraits` (1455-1598) | `HUDScreen.ActiveTraitOrder`（`Keepsake`/`Spell`/`Assist`）、`HUDScreen.ActiveTraitComponents`、`SessionMapState.HUDTraitsShown`、`IsShownInHUD(trait)` | **原生补齐**：`Keepsake`、`Spell`、`TimedBuffKeepsake`、`ChaosTimeCurse` 以纯展示形态加入本地英雄，在左下角活跃栏按原版图标、稀有度框、排序渲染。 | 见第三节逐槽位零副作用证明。 |
| **左上角统计栏（祝福数/阿卡纳/恐惧/悬赏/梦境）** | `UpdateTraitSummary` (1841-1902) | `CurrentHubRoom == nil`、`ShowingCombatUI`、`CurrentRun.Hero.VisibleTraitCount`、`HUDScreen.Components.TraitCount/MetaUpgradeCount/ShrinePointCount/BountyActive/DreamActive` | **原生自动恢复**：清 `CurrentHubRoom = nil` + `own_config` 刷新 `ShowCombatUI` 后，`TraitCount` 等组件随 `UpdateHeroTraitDictionary()` 的 `VisibleTraitCount` 自动显示并实时更新。 | 纯只读计数。 |
| **武器专属机制槽（5 把武器）** | `ShowAmmoUI` (499-563)、`ShowAxeUI` (565-641)、`ShowLobUI` (643-697)、`ShowDaggerUI` (699-767)、`ShowSuitUI` (769-842) 及对应 `Update*` / `Hide*` | `CurrentRun.Hero.Weapons.WeaponLob`、`HeroHasTrait("AxePerfectCriticalAspect"/"AxeRallyAspect"/"LobImpulseAspect"/"LobGunAspect"/"DaggerBlockAspect"/"SuitMarkCritAspect"/"SuitComboAspect")`、`ScreenAnchors.*` | **原生补齐**：`Config.KEEP_SETUP` 已保留 `SetupFrenzyUI`、`HideGunUI`、`SetupSkullImpulseUI`、`SetupPerfectCritUI`、`SetupSuitUI`、`DaggerBlockSetup`；`own_config` 切换武器时自动通过 `g.thread` 隐藏旧武器槽并调用 `ShowCombatUI` 点亮新武器槽。 | 仅 UI 指示器；`WeaponLobAmmoDrop` 仍被 `Gate.LOCAL_SPAWN` 拦截，零本地实心掉落。 |
| **资源栏（金币 `Money` / 重随骰子 `NumRerolls`）** | `ShowResourceUIs` (50-69)、`ShowMoneyUI` (459-467)、`UpdateMoneyUI` (475-497)、`ShowRerollUI` (442-449)、`HideRerollUI` (451-453) | `GetResourceAmount("Money")`、`CurrentRun.NumRerolls`、`HUDScreen.Components.MoneyIcon`（右下 `RightOffset=40, BottomOffset=24`）、`RerollIcon`（`RightOffset=40, BottomOffset=66`）、`ResourceBackingShadow` | **金币原生补齐 + 重随镜态驱动**：`client/wallet_hud.lua` 保留原有资源汇总行（位于 `Y=980`，位于原生金币 `Y=1056` 与重随 `Y=1014` 之上，无视觉重叠），同时在 `CurrentHubRoom == nil` 且 `HUDScreen.Components.MoneyIcon.Id` 存在时，**不写 `GameState`**、直接以只读显示方式同步 `own.wal.r.Money` 到原版 `HUDScreen.Components.MoneyIcon`（`ModifyTextBox` + `SetAlpha`）。`NumRerolls` 随 `HubLocal.mirror` 同步的 `CurrentRun.NumRerolls` 原生显示（若后续需战斗中实时扣骰动画，可在 `snap2.hud[seat]` 增加可选 `rr` 字段，本次保持线协议零变更）。 | 严守 `wallet_hud.lua` 不写 `GameState` 纪律，零持久化/零平台副作用。 |
| **Boss 血条** | 位于 `UILogic.lua:1343-1415`（原版敌方 Boss 血条由 `ActiveEnemies` 驱动） | 权威 `ActiveEnemies` / `Encounter.UseGroupHealthBar` | **已原版化（`client/boss_bar.lua`）**：客机不运行本地 `ActiveEnemies`，由 `snap2.room.boss` 驱动原版 `BossHealthBarBack`/`BossHealthBarFillFalloff`/`BossHealthBarFill` 障碍与 `EnemyHealthBarFillBoss` 动画，与 `HUDLogic` 无冲突。 | 纯显示，`H2TView = true`。 |
| **右上目标提示 / 生物群系倒计时** | `ShowObjectivesUI` (`ObjectiveLogic.lua:380-390`)、`BiomeSpeedTimerLoop` (`RoomLogic.lua:1215`)、`UpdateTimers` (`RunLogic.lua:2687-2695`) | `ScreenState.ActiveObjectives`、`CurrentRun.ActiveBiomeTimer`、`CurrentRun.BiomeTime` | **不适用本地驱动（按需保留）**：客机不运行本地遭遇战与新手引导，不应自行触发 `CheckAutoObjectiveSets` 或本地 `BiomeSpeedTimerLoop`（后者到期会触发本地扣血/演出）；权威端控制全局遭遇与限时契约。 | 避免本地假倒计时与本地扣血。 |

---

## 三、`Mana / Keepsake / Spell` 与定时祝福如何做到严格零 D040 副作用

`gameplay/seat_config.lua` 将上述祝福划分为 **纯展示类（`DISPLAY_ONLY_SLOTS` / `DISPLAY_ONLY_TRAITS`）**，在 `Config.localCopy(data)` 中对本地副本实施四层防护：

1. **`Slot = "Mana"`（9 位奥林匹斯神祇回魔祝福，如 `ZeusManaBoon`、`ApolloManaBoon`、`AresManaBoon`、`PoseidonManaBoon`、`DemeterManaBoon` 等）**
   - 风险源：`SetupFunction`（如 `CheckZeusManaSpawn` 刷蓝球、`WeakCrowdMana`、`IdleManaRegenSetup`）、`OnProjectileDeathFunction`（`CheckApolloManaRestore`）、`OnEnemyDamagedAction`（`CheckAresManaBloodDrop` 刷血滴、`CheckManaOnHit`）、`OnManaSpendAction` / `OnWeaponFiredFunctions`（`PoseidonManaBoon`）、`AcquireFunctionName`、`LastMomentManaRechargeArgs`、`OnDamagedManaConversionFlat`、`OnExpire`。
   - 净化方式：`Config.localCopy` 剥离上述全部回调、触发器、设置函数与 `PropertyChanges`，仅保留 `Name`、`Slot = "Mana"`、`Icon`、`Rarity`、`Frame`/`FrameRarities`、`StackNum`。
   - 效果：在左侧第 5 槽位（`ManaSlotIcon`）以原版图标、稀有度框、等级完整显示；法力值仍 100% 由权威 `snap2.hud[seat].mp` 驱动，零本地回蓝、零本地掉落物生成。

2. **`Slot = "Keepsake"`（全部 30+ 个信物，含 `BlockDeathKeepsake`、`ReincarnationKeepsake`、`ArmorGainKeepsake`、`TimedBuffKeepsake` 等）**
   - 风险源：`SetupFunction`（加护甲/定时增益）、`AcquireFunctionName`（加最大法力/刷法术球/改奖励商店权重/开倒计时）、`FromLootOnUpdate = true`（跨房触发 `AcquireFunctionName`）、`AddLastStand`（修改本地 `LastStands`）、`RemainingUses` / `RoomsPerUpgrade` / `OnExpire` / `PropertyChanges` / `EquipVoiceLines`。
   - 净化方式：全部剥离；`GiftTrait` 自带 `ShowInHUD = true`、`Slot = "Keepsake"`、`ActiveSlotOffsetIndex = 0` 与 `FrameRarities`，原版 `TraitUIAdd` 自动画在左下角活跃栏第 1 位。
   - 特例 **`TimedBuffKeepsake`（赫尔墨斯银铃）**：原版 `RunLogic.lua:2622-2633` 每帧在 `UpdateTimers(elapsed)` 中执行 `traitData.CurrentTime = traitData.CurrentTime - elapsed`，且在 `CurrentTime <= 0 and (CurrentTime + elapsed) > 0` 时调用 `EndTimedBuff`、`TimedBuffExpiredPresentation`、`ReduceTraitUses`。若 `CurrentTime` 为 `nil` 会每帧抛算术错误！因此本地副本显式设 **`data.CurrentTime = -1`**（已过零点，`-1 - elapsed` 永远不满足 `CurrentTime + elapsed > 0`），既零报错、又永不触发过期回调与演出。

3. **`ChaosTimeCurse`（混沌限时诅咒）**
   - 风险源：`RunLogic.lua:2635-2685` 在 `UpdateTimers(elapsed)` 中倒计时，过 30s/10s 触发警告演出，归零时触发 `Heal` 或 `SacrificeHealth`（扣 500 血）并 `RemoveTraitData`。
   - 净化方式：剥离 `StartingTime` / `RemainingUses` / `AcquireFunctionName` / `OnExpire`；设 **`data.CurrentTime = -1`**（所有三个 `> 30` / `> 0` / `> 10` 分支恒为假，永不扣血/回血/自删/报错），同时设 `data.ShowInHUD = true` 使其继续在左下栏展示图标。

4. **`Slot = "Spell"`（塞勒涅 8 个降月，含 `SpellLaserTrait`、`SpellSummonTrait`、`SpellPotionTrait`、`SpellTimeSlowTrait` 等）**
   - 风险源：`AddTraitToHero` 会调用 `EquipReferencedWeapons` 装备 `PreEquipWeapons`（本地按 `Shout` 可能触发召唤物/时间减速/回血）；`ApplyTraitSetupFunctions` 会调用 `CheckChargeFunctionName`；`ManaLogic.lua:301` 消耗法力会调用 `ChargeSpell` 给降月充能并启用武器；`OnProjectileDeathFunction` / `OnEnemyDeathFunction` 记录击杀/充能。
   - 净化方式：
     1. 剥离 `CheckChargeFunctionName`、`SetupFunction`、`OnProjectileDeathFunction`、`OnEnemyDeathFunction`、`PropertyChanges`、`OnExpire`；
     2. 在 `own_config.lua` 调用 `AddTraitToHero` 前暂存并置空 `data.PreEquipWeapons`，传入 `SkipAddToHUD = true`，使 `EquipReferencedWeapons` **永不装备任何 `WeaponSpell*`**；添加完成后在已插入的 `added` 实例上恢复 `added.PreEquipWeapons = spellWeapons`，确保原版 `CreateSpellHUD` (`SpellPresentation.lua:141`)、`UpdateSpellActiveStatus` (`SpellLogic.lua:306`) 不空引用；
     3. `Gate.startRoom` 与 `own_config.refreshHud` 置 `SessionMapState.BlockSpellCharge = true` 且 `CurrentRun.SpellCharge = CurrentRun.SpellCharge or 0`，彻底阻断本地 `ChargeSpell` 并消除 nil 算术错；
     4. 对 `SpellPotionTrait` 保留 `RemainingUses = 0`（满足 `HUDLogic.lua:1556` `traitData.RemainingUses <= 0` 不报 nil 比较错，且 `ChargeSpell` 立即返回）。

5. **跨房 `DoPatches()` 防复活屏障（`hack/guest_gate.lua`）**
   - `Gate.follow` 在调用底层 `LoadMap` 前将本地英雄上带 `H2TLocalSafe = true` 标记的净化祝福暂存至 `state.followTraits`（并清空其过期 UI 锚点 ID），将 `hero.Traits` 暂置空表；`DoPatches()` 运行时不再误判缺失字段并重加未净化祝福；进入 `Gate.startRoom` 后在 `SetupHeroObject` 之前立即恢复 `state.followTraits`，使新房首帧 `ShowCombatUI` 直接绘制全部净化祝福，既零闪烁、又杜绝 `DoPatches` 复活任何危险回调。
