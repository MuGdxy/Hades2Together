# D118 玩家等价全可观测工具簇与团队战术指令架构调研

> 分支：`h2t-d118-player-tools`（基于 `h2t-development @ 1172fb1`）  
> 调研对象：零售版《Hades II》（Steam `Content/Scripts` & `Content/Game`）、本仓库 `src/` 权威/客机实现、`native/host-input/` 与 `tools/player/`、`tools/dual/guest-probe.lua`。  
> 边界说明：本文为纯只读调研与独立工具设计，不修改 `src/` 发行代码、不修改 `tools/player/run_dual_brain.py`、不触碰 `Saved Games`。

---

## 0. 核心原则：玩家等价全可观测与反作弊红线

**玩家等价全可观测原则（Player-Equivalence Full Observability）**：凡人类玩家在联机对局中通过游戏界面、按键设置页、队友口头交流或屏幕可见信息能够合法获知的内容（队友武器/形态/祝福/诅咒/当前打开的祝福三选一、实时血蓝与受控状态、玩家自身输入设备与自定义键位、队友实时位置、营地大釜/武器架/商店/钱包进度），Agent 均应配备**按需只读工具**查询，而不是靠盲猜或把巨量原始状态硬塞进每轮 Prompt。

**反作弊硬红线（严格继承 D040 / D094 / D107）**：
1. **绝不透视视野外敌人**：所有敌人实体在进入工具层前必须经过视口裁剪（默认 `VIEWPORT_HALF_W = 1050.0`, `VIEWPORT_HALF_H = 650.0`，见 `tools/player/cli.py:146-185, 257-261`），视野外的敌人坐标与存在性一律剔除。
2. **绝不泄露怪物内部状态与冷却**：严格剥离一切敌方内部 AI/技能/冷却/攻击计划字段（继承并扩展 `tools/player/cli.py:151-169` 的 `FORBIDDEN_ENEMY_KEYS`，包括 `act`、`skills`、`attacks`、`aiState`、`ai_state`、`cooldowns`、`cooldown`、`abilities`、`behavior`、`nextAttack`、`weapon`、`moveSet`、`internalCooldowns`、`skillCooldowns`、`aggroTable`、`threatTable`、`rngState`、`seed` 等）。
3. **纯只读零副作用**：所有可观测工具均为纯读取/纯计算（不调用 `god`、`kill-all`、`teleport`、`reward take`、`state set` 等权威测试命令，不写回 `Saved Games`）。

---

## A. 跨席队友构筑与当前祝福三选一查看（`inspect_party` / `inspect_teammate_boons`）

### A.1 权威端与客机端现状盘点（源码依据）

| 状态维度 | 权威端持有位置 | 当前网络同步路径 | 客机端当前可见性（现状缺口） |
|---|---|---|---|
| 每席主武器与持有特质（祝福/形态/信物/塔罗/月相） | `src/hack/own_config.lua:32-44`（`Game:SeatConfigs` 调用 `Config.read(hero, primary)`）；`src/gameplay/seat_config.lua:47-91`（读 `hero.Weapons` 与 `hero.Traits` 生成 `{ w, tr = {{n, r, l}, ...} }`） | `src/authority/server.lua:684-689, 705-723` 经 `ownPart` 放入 `snap2.own.cfg`，**仅发给对应 `peer.playerId` 本席** | 仅本席可见（`src/client/view.lua:207-212` -> `view.ownConfig`，`tools/dual/guest-probe.lua:1149-1159`）；**看不到队友武器/形态/祝福** |
| 每席当前打开的祝福三选一 | `src/hack/reward.lua:33-43`（`Game:SeatBoons`）；`src/hack/stock_reward.lua:348-379`（`Reward.openBoon` 从 `share.member.rolls[round]` 产出 `{ op, loot, stack, opts = {{n, r, l, rep}, ...} }`）；`src/hack/stock_boon.lua:229-275` | `src/authority/server.lua:698, 708, 715` 放入 `snap2.own.boon`，**仅发给本席** | 仅本席可见（`src/client/view.lua:216-218` -> `view.ownBoon`，`src/client/boon_menu.lua:91-112, 300-327` 原生弹窗渲染）；**向导看不到新手屏幕上的三张卡** |
| 每席钱包资源 | `src/hack/seat_context_game.lua:201-210`（`Game:SeatWallets` 调 `Personal.walletView`）；`src/hack/seat_personal.lua:382-400`；`src/gameplay/seat_wallet.lua:19-54` | `src/authority/server.lua:691-696, 714` 放入 `snap2.own.wal`，**仅发给本席** | 仅本席可见（`src/client/view.lua:214` -> `view.ownWallet`）；队友大釜合资缺口未知 |
| 每席个人持久化配置（形态/信物/塔罗/武器解锁） | `src/gameplay/seat_state.lua:126-168`（`PrimaryWeaponName`、`LastWeaponUpgradeName`、`WeaponsUnlocked`、`LastAwardTrait`、`MetaUpgradeState`、`EquippedFamiliar`） | `src/hack/seat_personal.lua:40-51, 243-267` 随席位上下文切换；十字路靠 `hub_stream` 同步本席分区 | 仅本席可见 |
| 每席实时血量、魔力与输入锁 | `src/hack/world_view.lua:1074-1082, 1275-1288`（`hud[seat] = { hp, mhp, mp, mmp, blk, bmv }`） | `snap2.hud[seat]` **已广播给所有席位**（`src/protocol/messages.lua:309-313`） | `tools/dual/guest-probe.lua:1046-1054` 的 `allies` 仅抄了 `hp/maxHp`，**尚未导出队友 `mp/mmp` 与 `blk/bmv`** |

> 注：历史上早期原型曾规划 `src/client/held_boons.lua`，该文件在 D102–D104 架构收敛中已退役；当前客机由 `src/client/view.lua:207-219` 维护 `view.ownConfig` / `view.ownBoon` / `view.ownWallet`，并由 `src/hack/own_config.lua` + `src/client/boon_menu.lua` 原生驱动左侧祝福栏与三选一菜单。

### A.2 最小只读快照投影设计（未来接入协议的增量扩展方案）

为避免每帧（20 Hz）膨胀 `snap2` 字节数并严守 `Codec.MAX_BYTES`（`src/authority/server.lua:720-731`），跨席可观测数据应采用**版本化低频差分投影**（复用 `SeatConfig.track` / `SeatWallet.track` 相同的版本号 + `REFRESH = 5s` 模式）：

```json
{
  "party": {
    "v": 14,
    "seats": {
      "1": {
        "seat": 1,
        "name": "星光",
        "online": true,
        "weapon": "WeaponStaffSwing",
        "aspect": "BaseStaffAspect",
        "keepsake": "ArmorGainKeepsake",
        "hp": 68, "maxHp": 100, "mana": 0, "maxMana": 100, "reservedMana": 0,
        "lastStands": 1, "alive": true,
        "blocked": [], "blockMoveOnly": false,
        "traits": [
          { "name": "DemeterWeaponBoon", "rarity": "Rare", "level": 1 },
          { "name": "ApolloManaBoon", "rarity": "Common", "level": 1 },
          { "name": "EffectVulnerabilityMetaUpgrade", "rarity": "Epic", "level": 1 }
        ],
        "wallet": { "Money": 145, "MetaCurrency": 80, "MetaFabric": 3 },
        "openBoon": {
          "op": "4/1/1",
          "loot": "HestiaUpgrade",
          "stack": false,
          "options": [
            { "index": 1, "name": "HestiaSpecialBoon", "displayName": "烈焰绝技", "rarity": "Epic", "level": 1, "replaces": null },
            { "index": 2, "name": "HestiaSprintBoon", "displayName": "烈焰疾行", "rarity": "Rare", "level": 1, "replaces": null },
            { "index": 3, "name": "FireballManaSpecialBoon", "displayName": "熔火火球", "rarity": "Common", "level": 1, "replaces": null }
          ]
        }
      }
    }
  }
}
```

- **带宽开销**：4 人满员时全量 `party` 仅 ~2.2 KB，版本号未变时仅发 `{ "v": 14 }`（< 20 B）；`openBoon` 仅在某席正打开祝福菜单时存在（~240 B），选择完成即清空。
- **权限与隐私**：仅投影队友**已公开**的装备/祝福/当前三选一/血蓝与合资所需资源；绝不导出任何 RNG 种子、未拾取池或视野外实体。

### A.3 跨席「源起（Origination）」双诅咒增伤机制实查

经核查零售版脚本，**「源起」在多人联机下天然支持跨席触发，是团队配合性价比最高的全局增伤核心**：

1. **阿卡那牌定义**：`Content/Scripts/MetaUpgradeData.lua:887-934` 定义 `StatusVulnerability`（英文原名 *Origination*），关联特质 `TraitName = "EffectVulnerabilityMetaUpgrade"`。
2. **增伤倍率与门槛**：`Content/Scripts/TraitData_MetaUpgrade.lua:1050-1092` 定义：
   - `MinRequiredVulnerabilityEffects = 2`
   - `VulnerabilityMultiplier = { BaseValue = 1.25, SourceIsMultiplier = true }`
   - 稀有度倍率：`Common (1.0 -> +25%)` / `Rare (1.5 -> +37.5%)` / `Epic (2.0 -> +50%)` / `Heroic (2.5 -> +62.5%)`。
3. **跨席生效的引擎根因**：`Content/Scripts/CombatLogic.lua:4389-4406` 与 `4448-4476` 将所有 `IsVulnerabilityEffect = true` 的诅咒记录在**受害敌人的共享表** `victim.VulnerabilityEffects[categoryName] = true` 上，并在每次伤害结算（`CombatLogic.lua:703-706`）检查 `TableLength(victim.VulnerabilityEffects) >= modifierData.MinRequiredVulnerabilityEffects`。因此：**席 1 挂 1 种诅咒 + 席 2 挂另 1 种不同类别诅咒 = 敌方身上 `TableLength >= 2`，全队所有携带「源起」的席位立即共同吃满 +50% 增伤！**
4. **类别归并陷阱（必须精确建模）**：`CombatLogic.lua:4391-4398` 优先使用 `SharedVulnerabilityCategory`，其次 `DisplaySuffix`。经全量扫描 `Content/Scripts/EffectData.lua` 与 `Content/Scripts/TraitData_*.lua`，9 大奥林匹斯神祇的合法诅咒表如下：

| 诅咒类别 Key（`CombatLogic` 计入键） | 对应 `EffectData.lua` 条目与行号 | 神祇 | 中文名 | 实际挂该诅咒的代表祝福（`TraitData_*.lua` 实查行号） | 常见误区提示 |
|---|---|---|---|---|---|
| `Blind` | `BlindEffect` (`EffectData.lua:78-95`) | Apollo 阿波罗 | 目眩 | `ApolloCastBoon` (`:1558`), `ApolloSprintBoon` (`:1813`), `ApolloRetaliateBoon` (`:1977`), `BlindChanceBoon` (`:2121`) | `ApolloWeaponBoon`/`ApolloSpecialBoon` 只加范围与伤害，**不挂目眩** |
| `Amplify` | `DamageEchoEffect` (`EffectData.lua:159-169`) | Zeus 宙斯 | 霹雳 | `ZeusWeaponBoon` (`:30`), `ZeusSpecialBoon` (`:818`) | 需靠雷电普攻/特技挂霹雳 |
| `Burn` | `BurnEffect` (`EffectData.lua:259-302`) | Hestia 赫斯提亚 | 灼烧 | `HestiaWeaponBoon` (`:33`), `HestiaSpecialBoon` (`:825`), `HestiaCastBoon` (`:1427`), `BurnExplodeBoon` (`:2031`), `BurnStackBoon` (`:2201`) | 持续叠层易保持覆盖 |
| `Root` | `ChillEffect` (`EffectData.lua:388-402`) + `LegacyChillEffect` (`:439-447`) | Demeter 得墨忒尔 | 冻结/霜寒 | `DemeterWeaponBoon` (`:33`), `DemeterSpecialBoon` (`:837`), `DemeterCastBoon` (`:1408`), `DemeterSprintBoon` (`:1542`), `CastNovaBoon` (`:1724`) | 两者 `SharedVulnerabilityCategory = "Root"`，**叠加只算 1 类** |
| `Froth` | `AmplifyKnockbackEffect` (`EffectData.lua:535-547`) | Poseidon 波塞冬 | 泡沫 | `PoseidonCastBoon` (`:1517`), `PoseidonStatusBoon` (`:2356`) | `PoseidonWeaponBoon`/`PoseidonSpecialBoon` 本身不挂泡沫，需配合潮汐滑坡或法阵 |
| `Weak` | `WeakEffect` (`EffectData.lua:664-676`) | Aphrodite 阿弗洛狄忒 | 虚弱 | `AphroditeCastBoon` (`:1352`), `AphroditeSprintBoon` (`:1441`), `AphroditeManaBoon` (`:1554`) | `AphroditeWeaponBoon`/`AphroditeSpecialBoon` 仅提供近身增伤，**不挂虚弱** |
| `DamageShare` | `DamageShareEffect` (`EffectData.lua:724-749`) | Hera 赫拉 | 牵连 | `HeraWeaponBoon` (`:60`), `HeraSpecialBoon` (`:863`), `HeraCastBoon` (`:1415`), `HeraSprintBoon` (`:1638`), `LinkedDeathDamageBoon` (`:1950`) | 最稳全槽位挂诅咒神祇，极适合凑源起 |
| `Curse` | `AresStatus` (`EffectData.lua:1848-1860`) + `DelayedDamageEffect` (`:1830-1847`) | Ares 阿瑞斯 | 创伤 | `AresWeaponBoon` (`:31`), `AresSpecialBoon` (`:849`) | 两者 `SharedVulnerabilityCategory = "Curse"`，合并算 1 类 |
| `PoseidonWet` | `DelayedKnockbackEffect` (`EffectData.lua:516-533`) | Hephaestus 赫菲斯托斯 | 灼热/泄压 (Glow/Vent) | `MassiveKnockupBoon` (`TraitData_Hephaestus.lua:2018`) | 内部复用 `DisplaySuffix="PoseidonWet"`，Vfx 为 `HephaestusVentDecal` |

`tools/player/party_inspector.py` 的 `inspect_party_builds()` 与 `inspect_teammate_boon_choices()` 完整内置了上述精确映射表与类别归并逻辑。

---

## B. 玩家设备类型、自定义键位绑定与实时状态诊断（`inspect_player_settings` / `inspect_keybinds` / `inspect_teammate_state`）

### B.1 零售版《Hades II》设备类型与键位映射实查

1. **标准控制动作 ID 表**（`Content/Game/Text/zh-CN/ShellText.zh-CN.sjson:249-375` 与 `src/protocol/actions.lua:4` 完全一致）：
   - `Attack2` = 攻击（键鼠默认 `LMB / 左键`，Xbox 默认 `X`，PS 默认 `□`，Switch 默认 `Y`）
   - `Attack1` = 法阵（键鼠默认 `Q`，Xbox 默认 `B`，PS 默认 `○`，Switch 默认 `A`）
   - `Attack3` = 特技（键鼠默认 `RMB / 右键`，Xbox 默认 `Y`，PS 默认 `△`，Switch 默认 `X`）
   - `Rush` = 冲刺/奔跑（键鼠默认 `Space / 空格`，Xbox 默认 `A`，PS 默认 `✕`，Switch 默认 `B`）
   - `Use` = 互动（键鼠默认 `E`，Xbox 默认 `RB`，PS 默认 `R1`，Switch 默认 `R`）
   - `Shout` = 巫咒/月相（键鼠默认 `F`，Xbox 默认 `RT`，PS 默认 `R2`，Switch 默认 `ZR`）
   - 其余功能键：`Reload`（装填）、`SpecialInteract`（致意）、`Gift`（礼物）、`Codex`（暗影之书）、`Inventory`（物品栏）、`AdvancedTooltip`（祝福详情）、`Reroll`（重塑）。
2. **输入设备类型判定与配置来源**：
   - **手柄型号识别表**：`Content/Game/GamePadModels.sjson:6-157` 枚举了 `GamePadModelId`：`PS4(0)`、`PS5(1)`、`Xbox360(2)`、`XboxOne(3)`、`XboxSeries(4)`、`SwitchPro(5)`。
   - **键鼠 / 手柄模式配置**：零售脚本通过 `GetConfigOptionValue({ Name = "UseMouse" })` 判断光标瞄准模式（`WeaponLogic.lua:126, 493`、`SpellLogic.lua:1865, 1953`、`UILogic.lua:233, 532, 899`），通过 `ConfigOptionCache.SprintAutoHold`（`RunLogic.lua:2454, 2512`、`WeaponLogic.lua:124-140`）记录自动持续奔跑习惯；键位界面由引擎内置 `KeyMappingScreen.sjson`（`Content/Game/GUI/KeyMappingScreen.sjson:1-191`）与 `MiscSettingsScreen.sjson` 渲染，玩家改键持久化至用户配置 `GlobalSettingsWin.sjson`。
   - **H2T 联机环境下的真实设备检测**：由于 `src/hack/aim.lua:20-29, 114-120` 在联机会话中强制将内存中 `UseMouse = false`（但不写回 `GlobalSettingsWin.sjson`），**不可单凭 `GetConfigOptionValue("UseMouse")` 误判玩家在用手柄**！正确做法是结合 `native/host-input/local-device.hpp:133-182`（`rom.data.h2t_local_device` 返回 `padConnected`（跳过 `SDL_JoystickIsVirtual` 的真实实体手柄）与 `mouseActive`（前台非穿透窗口光标活跃））以及客户端只读解析出的改键映射（`RemappableControl` 运行时绑定 / `GlobalSettingsWin.sjson` 只读缓存），由客户端上报自身 `{ deviceType, gamepadModel, keybinds, sprintAutoHold }` 摘要给 `party` 只读视图。

### B.2 实时技能释放失败诊断链路（源码依据）

当队友发问「为什么我放不出技能 / 蓄力放不出来 / 月相按了没反应？」时，按优先级依次排查以下 6 类零售状态：

1. **角色倒地 / 阵亡**：`hud[seat].hp <= 0` 或 `alive == false`（`src/hack/world_view.lua:1280`）。
2. **输入封锁（Input / Control Block）**：`src/hack/input_route.lua:309-367`（`Game:SeatInputBlock` 汇总 `talk` / `cutscene` / `cutsceneBarrier` / `stock:*` 原因并经 `src/hack/world_view.lua:1280-1288` 写入 `hud[seat].blk` 与 `bmv`）；若 `bmv = true` 表示仅攻击/战斗控制被封（如死亡抗拒无敌帧 `CombatControlsDefaults`），移动仍可用。
3. **按键未绑定**：玩家在 `KeyMappingScreen` 清空了该动作绑定（`KeyMappingScreen_UnmappedControl`，值为空或 `"--"`）。
4. **魔力不足或被预留（Out of Mana / Primed Mana）**：
   - `Content/Scripts/ManaLogic.lua:129-201`（`GetManaCost` / `ManaReservationCost`）与 `ManaLogic.lua:519-521`（`IsOutOfMana`）；
   - `Content/Scripts/WeaponLogic.lua:1004-1127`（欧米茄蓄力技能在 `manaCost > CurrentRun.Hero.Mana` 时触发 `OutOfManaFunctionName` 并强制中止蓄力）；
   - `Content/Scripts/HUDLogic.lua:848-905`（`GetHeroMaxAvailableMana()` 计算扣除预留魔力后的实际可用上限，如赫拉「祖荫汇流」多次触发导致蓝条被锁死）。
   - **联动回蓝祝福精准报键**：自动读取队友 `traits` 中的 `Slot = "Mana"` 祝福（9 位神祇均已实查：`ApolloManaBoon` `TraitData_Apollo.lua:1890` 需站在法阵内/法阵结束回蓝、`DemeterManaBoon` `TraitData_Demeter.lua:1627` 站定不动回蓝、`HeraManaBoon` `TraitData_Hera.lua:1708` 自动补满但预留上限、`HestiaManaBoon` `TraitData_Hestia.lua:1575` 普攻/特技命中回蓝、`AphroditeManaBoon` `TraitData_Aphrodite.lua:1509` 靠近虚弱敌人回蓝、`ZeusManaBoon` `TraitData_Zeus.lua:1486` 拾取以太球回蓝、`PoseidonManaBoon` `TraitData_Poseidon.lua:1888` 概率掉回蓝球、`HephaestusManaBoon` `TraitData_Hephaestus.lua:1571` 受击回蓝、`AresManaBoon` `TraitData_Ares.lua:1393` 拾取血滴回蓝），直接套入玩家的**真实键位**生成一句可立即照做的指引：
     > 例：检测到 `mana = 0 / 100`，持有 `ApolloManaBoon`，键位 `{ Attack1: "Q", Attack3: "右键" }` → 诊断输出：**「你蓝都空了，按 Q 铺法阵回蓝，再长按右键蓄力放欧米茄特技！」**
5. **巫咒（Hex / `Shout`）未装备、未充能或被锁**：`Content/Scripts/SpellLogic.lua:205-332`（`SessionMapState.BlockSpellCharge`、`CanChargeSpell()`、`CurrentRun.SpellCharge < manaSpend`、`SpellSummonTrait` 需本房已有击杀目标）。
6. **技能冷却 / 武器弹药耗尽 / 尚未解锁**：`Content/Scripts/HUDLogic.lua:723-746`（`SessionState.GlobalCooldowns` 如双刃格挡冷却、赫菲斯托斯锻打冷却），以及阿根特颅骨 `WeaponLob` 弹药耗尽（`HelpText.zh-CN.sjson:797` `{!Icons.LobAmmo} 不足！`）。

---

## C. 队友实时位置与编队战术指令（`inspect_teammates` + `combatPlan` 扩展）

### C.1 队友位置数据源与 D047 仇恨规则

- **地牢战斗内**：`snap2.ents` 中 `c == "hero"` 实体实时携带所有席位精确世界坐标 `(x, y, a)`（`src/hack/world_view.lua:1207`），`tools/dual/guest-probe.lua:1046-1054` 已导出为 `allies`，`tools/player/cli.py:262` 计算了相对距离 `dist` 与方位角 `angleDeg`。
- **十字路营地内（本地模式 D068）**：`src/authority/server.lua:754-758` 经 `HubPeersFor` 中继其他席位坐标，`tools/dual/guest-probe.lua:1107-1116` 导出同地图 `allies`（含 `map` 与 `busy` 状态）。
- **D047 P5 80% 仇恨机制（`src/gameplay/aggro.lua:1-66`）**：
  - `Aggro.DEFAULT_P = 0.8`（`:20`），在每次原版 `GetTargetId` 选目标决策点（`Aggro.pick`, `:47-65`）：
    - 若已有席位对该怪造成过伤害（`last` 在在线存活候选席中），则以 **80% 概率锁定 `last`**（`"attacker"`），20% 概率均匀选其他席位（`"other"`）；
    - 若尚未受击（或上次攻击者已倒地/离线），则按原版距离规则锁定**最近席位**（`"closest"`）。
  - 这一机制为「拉一下追我的怪（`pull_aggro`）」提供了确定性的纯玩家战术抓手：**无需任何嘲讽作弊接口，只需让 Agent 立即对追击队友的可见敌人打出一发快速伤害刷新 `lastAttacker`，即可夺取 80% 仇恨，随后向远离队友的切向/反方向风筝拉走！**

### C.2 `combatPlan` 结构化战术字段扩展与 A* 落位规则

在完全向后兼容 `tools/player/run_dual_brain.py:172-186, 362-393` 既有 `combatPlan`（`stance`、`preferredRangePx`、`primarySkill`、`targetPriority`、`tacticalNote`）与 `directFast` 字段的前提下，新增 `combatPlan.squadDirective` 扩展槽与 `astarTarget` 落位补丁（衔接 `tools/player/navigator.py` 的全房静态 2D 网格 + 8 方向 `nearbyClearance` 雷达 + `FORBIDDEN_DOOR_RADIUS = 220px` 禁行区）：

| 自然语言指令 | 标准 `intent` | A* 目标落位计算规则 | `combatPlan` / 战术行为 | 安全与雷达约束 |
|---|---|---|---|---|
| 「你过来一下」「集合」 | `come_here` | 取队友坐标沿 `self -> teammate` 反方向回退 `145px`（避免叠模与挤占站位） | `stance="balanced"`, `formation="rally"`, 非战斗切 `directFast.objective="go_to_ally"` | 若落点落入 `nearbyClearance.blocked` 方向或 `forbidden_zones`，按顺/逆时针 45° 扇区旋转寻最近 `open` 落点 |
| 「离我远点防 AOE」「散开」 | `spread_aoe` | 取 `teammate -> self` 单位向量向外延伸至安全间距 `>= 420px`（若两席重合则取默认切向或最近 `open` 方向） | `stance="dodge_first"`, `formation="spread"`, `minDistToAllyPx=380`, 保持侧翼/对角输出防双吃 Boss 范围技 | 检查 8 方向雷达与禁行门区，禁止为散开而贴墙卡角或误触自动切图门 |
| 「帮我控怪」「冻住追我的」 | `crowd_control` | 仅在**视口内可见活敌**中筛选距离队友 `<= 320px` 的威胁怪群质心，回退 `240px` 作为安全施法/特技站位 | `primarySkill="cast"`（优先法阵/冰冻/目眩/虚弱），`targetPriority="优先控制贴近队友的敌群"` | 严禁读取视野外敌人；若无可见威胁怪则落位队友侧翼 `200px` 护卫 |
| 「拉一下追我的怪」「帮我拉仇恨」 | `pull_aggro` | 仅在**视口内可见活敌**中选距离队友最近的追击怪；第一阶段切入射程内快速挂伤刷新 D047 `lastAttacker`（夺取 80% 仇恨），第二阶段沿远离队友方向（距离队友 `>= 360px`）风筝 | `aggroRole="taunt_and_kite"`, `primarySkill="special"` 或快速 `attack`，`tacticalNote` 写明「先打一下抢 80% 仇恨再向反方向拉开」 | 同上，仅消费视口内可见敌人且剥离所有内部冷却/AI 字段 |
| 「去码头钓鱼」「去大釜看配方」等 | `visit_poi` | 从十字路 POI 注册表（见下表）解析目标点 `poiId`、所在房间（`Hub_Main` / `Hub_PreRun`）、解锁门槛与坐标，下发 `directFast` + A* 寻路目标 | 非战斗 `directFast.objective="go_to_poi"`，若目标在另一张营地图（如 `Hub_Main` ↔ `Hub_PreRun`）则先规划经联络门换图 | 先校验 `WorldUpgradesAdded` / `WeaponsUnlocked`（如钓鱼需 `WorldUpgradeFishingPoint` 与 `ToolFishingRod`），未解锁时礼貌提醒而非死走 |

### C.3 十字路营地 POI 注册表（零售 `DeathLoopData.lua` 实查依据）

| `poi_id` | 中文别名 | 所在地图 | 零售障碍名 / ObjectId / 交互函数（`DeathLoopData.lua` 行号） | 解锁前提 |
|---|---|---|---|---|
| `cauldron` | 大釜 / 炼金大釜 / 看配方 | `Hub_Main` | `GhostAdmin` (`[558175]`, `:3970-3978`, `UseGhostAdmin`) | 开局可用 |
| `fishing_pier` | 码头 / 钓鱼码头 / 钓鱼 | `Hub_Main` | `FishingPoint` (`:376-383, 1988-1991, 3453-3458`, `HarvestLogic.lua:976 UseFishingPoint`) | `WorldUpgradeFishingPoint` + `ToolFishingRod` |
| `broker` | 经纪人 / 商店 / 集市 | `Hub_Main` | `Market` (`[558096]`, `:3543-3553`, `UseMarketObject`) | `WorldUpgradeMarket` |
| `mailbox` | 卡戎邮箱 / 补给箱 / 快递 | `Hub_Main` | `Mailbox` (`[583652]`, `:3838-3847`, `UseMailboxObject`) | `CharonWithHecate01` / 邮箱解锁 |
| `garden` | 花园 / 种菜 / 苗圃 | `Hub_Main` | `HubGardenPlot` (`[558335, 558337, 583643]`, `:4081-4096`, `GardenLogic.lua:15 UseGardenPlot`) | `WorldUpgradeGarden` |
| `hot_springs` | 温泉 / 浴池 | `Hub_Main` | `HotSpringsInteract` (`[589481]`, `:4377-4385`) | `WorldUpgradeBathHouse` |
| `taverna` | 酒馆 / 旅店 | `Hub_Main` | `TavernaCelebration` (`[800741]`, `:361-372, 5125-5134`) | `WorldUpgradeTaverna` |
| `quest_log` | 命运之书 / 预言板 | `Hub_Main` | `QuestLog` (`:4197-4216`, `UseQuestLog`) | `WorldUpgradeQuestLog` |
| `weapon_shop` | 银池 / 武器架 / 武器形态 | `Hub_PreRun` | `WeaponShop` (`[558210]`, `:6231-6239`, `UseWeaponShop`) | 进入 `Hub_PreRun` 可用 |
| `arcana_altar` | 塔罗坛 / 阿卡那祭坛 | `Hub_PreRun` | `UseMetaUpgradeWorldObject` (`:6201-6205`, `OpenMetaUpgradeCardScreen`) | 进入 `Hub_PreRun` 可用 |
| `bounty_board` | 漆黑之石 / 混沌试炼板 | `Hub_PreRun` | `BountyBoard` (`[561146]`, `:6460-6480`, `UseBountyBoard`) | `WorldUpgradeBountyBoard` |
| `shrine` | 暗夜誓约台 / 热度台 | `Hub_PreRun` | `Shrine` (`[589694]`, `:6562-6569`, `UseShrineObject`) | 誓约台解锁 |

---

## D. 营地养成与经济辅助 + D110 异步 Wiki 联动

### D.1 只读经济与解锁状态模型

1. **个人钱包 vs 世界库存分区**：依据 `src/gameplay/seat_state.lua:36-48, 98-105`，`Resources` 中除 3 种剧情钥匙（`HadesSpearPoints`、`MixerMythic`、`MixerShadow`）走世界库存外，其余金币（`Money`）、骨灰（`MetaCurrency`）、灵魂灰（`MetaCardPointsCommon`）、灵能（`MemPointsCommon`）、暗夜矿石与植物材料均为**每席独立持有**；采集工具（`ToolPickaxe`、`ToolFishingRod` 等 8 项）解锁为世界共享，武器与形态解锁（`WeaponsUnlocked`）随席独立。
2. **大釜咒语合资缺口**：`src/hack/world_purchase.lua:108-252`（`Game:WorldBuyShortfall` / `Game:WorldBuyExecute`）规定大釜世界升级要求**所有在线席位均能支付个人材料**，任一席短缺即全员拒绝；世界钥匙仅扣除一次。只读工具 `inspect_camp_economy(snapshot)` 据此汇总全队可负担/差额清单（按席列出 `seat -> missing resource -> have/need`），提前提醒全队去补采对应材料。
3. **卡戎商店与武器形态查看**：
   - 地牢卡戎商店由 `Content/Scripts/StoreLogic.lua:594-675`（`SpawnStoreItemsInWorld`）写入 `CurrentRun.CurrentRoom.Store.SpawnedStoreItems`，经 `player-observe.json` 的 `shopItems`（视口内）+ 钱包 `Money` 做性价比与血线评估；
   - 营地银池武器/形态列表对应 `Content/Scripts/WeaponShopLogic.lua:142-210`（`WeaponShopItemData` 与 `GameState.WorldUpgradesAdded` / `WeaponsUnlocked`）；
   - 大釜可用配方对应 `Content/Scripts/GhostAdminLogic.lua:168-250`（`WorldUpgradeData`、`WorldUpgradesAdded`、`WorldUpgradesRevealed`、`CookStatus`）。

### D.2 联动 D110 异步 Wiki 查攻略（`tools/player/wiki_lookup.py`）

当 `inspect_camp_economy` 或 `inspect_teammate_boon_choices` 遇到以下场景时，自动产出结构化的 `wikiSuggestions`（对齐 D110 `tools/player/skills/web-wiki-guide/SKILL.md` 的异步非阻塞 `wikiLookup` 契约，绝不阻塞战斗主循环）：
- 大釜配方或武器形态缺少未知稀有材料（如 `MixerOBoss`、`OreChaosProving`、`PlantFMoly`）→ 异步查询 `topic="material"` 获取准确产出大区与采集工具；
- 队友三选一出现未熟悉的双重祝福（Duo Boon）或武器隐藏形态 → 异步查询 `topic="boon"` / `topic="weapon"`，待黑板异步回推 `kind="guide_result"` 后在安全间隙为队友讲解；
- 跨席凑源起或备战 Boss 机制时 → 异步查询 `topic="boss"` / `topic="curse"` 补充准确攻略，杜绝凭空编造数值。

---

## E. 交付模块总览

| 文件 | 角色 |
|---|---|
| `docs/research/d118-player-observability.md` | 本文档：全可观测架构、精确零售/本仓源码行号依据、投影 Schema 与反作弊边界 |
| `tools/player/party_inspector.py` | 纯标准库只读工具模块 + Unix CLI（`inspect_party_builds`、`inspect_teammate_boon_choices`、`diagnose_player_ability_issue`、`compute_squad_directive`、`inspect_camp_economy`、反作弊清洗守卫） |
| `tools/player/skills/squad-tactics/SKILL.md` | `applies_to: [slow]` 慢脑技能：按需工具调用、新手教学与跨席配合、营地陪伴、主动抛话题与 NPC 情感连续性 |
| `tests/test_party_inspector.py` | 离线全量单元测试（覆盖全部工具函数、反作弊过滤、Unix CLI `--help`/`--json` 与 `SKILL.md` 规范校验） |
