# 战斗特殊机制的多人风险（combatrisk）

用户要求：战斗测试只做值得做的特定守卫或特殊精英，**以阅读 Hades II 原版代码为准，先看风险再决定测不测**。本文只读原版脚本、不启动游戏，给出风险总表、逐个说明、建议测试清单和需要新增的机制。

- 原版：`C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts`，脚本摘要 `3bfc0b4f858fc28f`（与 `tools/research/seat_fields.tsv` 的 P4 盘点同一份，Hades II v1.143476）。下文 `文件:行` 都指这份脚本。
- 对照的现有机制：席位上下文 P1–P4（`docs/seat-context.md`，h2t-development）；P5 敌人选目标与每席 use（h2t-p5use `a6af0fb`，**尚未合入 h2t-development**，文中“P5 覆盖”都以它合入为前提）；对话路线（h2t-dialog `64cbc77`，`docs/dialogue.md`）。
- 方法：先抽出每个守卫/小首领数据文件（`EnemyData_*`、`WeaponData_*`）引用的全部 Lua 函数，筛出函数体里碰 `CurrentRun.Hero`、全局玩家状态（`AddInputBlock`、`ToggleCombatControl`、`TogglePlayerMove`、`SetPlayerInvulnerable`、`AddPlayerImmuneToForce`、`SetPlayerFade`）、传送/施力、时间倍率、镜头的函数；再全局扫描引擎距离通知（`Notify*Distance`）与“英雄已死即停”的判断。抽取脚本见附录。
- 判断每处风险的关键是**这段代码运行时 `CurrentRun.Hero` 是哪一席**。按 P1/P5 的规则只有下列几种：

| 运行位置 | 上下文（谁是“那个英雄”） | 依据 |
| --- | --- | --- |
| 引擎触发器任务（效果施加/清除、命中、受伤） | triggerArgs 指名的席（`Victim` 优先） | P1 §2 |
| `Damage` 同步作用域，含其中同步调用的 `Kill` → `KillEnemy` → `OnDeathFunctionName`（`CombatLogic.lua:3947-3948`） | 受害者是席位英雄用受害者，否则攻击者：**守卫击杀演出跑在击杀者那一席** | P1 §2 |
| 敌人 AI 任务（`thread(SetAI, …)`） | P5：最近一次 `GetTargetId` 选中的席，跨 `wait` 保持 | P5 §12.1 |
| `StagedAI` 的阶段转换 `TransitionFunction`（`EnemyAILogic.lua:5755`） | 同上：**换阶段那一刻 AI 正瞄准的那一席**，对玩家来说是随机的一席 | P5 §12.1 |
| 敌人的附加 AI（`AdditionalAIFunctions`，`RoomLogic.lua:3585-3588`）且从不调 `GetTargetId` | 发起时的上下文，之后不变 | P1 §2 继承规则 |
| 房间/遭遇线程（从顶层发起） | 发起时的代表席（D049），之后**不随代表席变化**；该席倒下也不换 | P1 §2 |

## 1. 结论

**高风险 6 项**，都在主线必经或高频的战斗里，且现有机制没有覆盖：

1. **克洛诺斯换阶段只把一席搬到新场地**（R1）：其他席留在旧场地。
2. **原版输入封锁是全局的**（R2）：只针对一席的机制（抓取、拾取演出、催眠、最终阶段死亡抗拒）会冻住所有席。
3. **波吕斐摩斯抓取访客席**（R3）：R2 加上对访客单位的传送/抛掷、本席预测纠正，以及写在“演出函数”里的抛掷逻辑。
4. **雾发射器（厄瑞玻斯小首领与精英属性 Fog）能不能被打只看一席**（R4）。
5. **提丰假死阶段只把一席变成幼年梅、占点只看这一席**（R5，属需求矛盾，先请用户决定）。
6. **赫卡忒变形访客席**（R6）：规则本身按席运行，但变形武器装在原生访客单位上、`MapState.EquippedWeapons` 两席共用，都没有验证过。

**根因归并为 7 个通用机制缺口**（§4），不按守卫写特例：每席输入封锁、“C 全员”入口与英雄原语扇出、世界线程的距离通知改为任一席、代表席任务跟随存活席、时间倍率进快照、原生访客单位武器、演出函数中的逻辑不可当空操作替换。

**建议实机测 5 个跳转**（§3.1）：克洛诺斯 1→2 阶段、波吕斐摩斯抓取席 2、赫卡忒变形席 2、雾发射器席 2 在雾内、克洛诺斯减速。提丰假死等用户决定后再测。其余 5 项离线测即可（§3.2），16 项不必测（§2 低风险行）。

## 2. 风险总表（按风险排序）

| # | 机制 | 守卫/精英（区域） | 原版出处 | 多人下的后果 | 现有覆盖 | 风险 | 建议 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| R1 | 换阶段传送“那个英雄”到新场地 | 克洛诺斯（I_Boss01，主线 2.11/2.12/9.x） | `PresentationBiomeI.lua:826`、`:862`（`Teleport` 英雄到 645921/772106），`:721` 无敌，`:803-809`/`:839-845` 只给该席重置投石弹药，`:838` 静音 | 只有 AI 当时瞄准的一席到新场地；其他席留在第 1/2 阶段区域，镜头钳位已换到 `CameraClamps2/3`，可能走不回去、看不到守卫 | 无 | 高 | 实机 L1 |
| R2 | 原版输入封锁全局：`AddInputBlock` → 引擎 `IsInputAllowed`，两条输入通道都查它 | 波吕斐摩斯抓取、宙斯魔力/饮品拾取、Mati 催眠、最终阶段死亡抗拒 | `EnemyAILogic.lua:6121`、`PresentationBiomeN.lua:14`、`PowersLogic.lua:1976`、`:2080`、`EffectLogic.lua:264`、`CombatLogic.lua:2284`（`ToggleCombatControl`）；H2T：`src/hack/guest_input.lua:230`、`src/hack/host_input.lua:153` | 一席被抓/拾取/抗拒时**所有席**的输入都被拒（`stock input blocked`）；反过来 `ToggleControl`/`ToggleMove` 是否作用于原生访客采样器未知 | 无（`Game:SeatInputBlock` 只有 talk/cutscene） | 高 | 实机 L2 + 离线 O5 |
| R3 | 抓取并抛掷一席 | 波吕斐摩斯（N_Boss01，主线 5.4） | `EnemyAILogic.lua:6120-6168`（`PolyphemusPickup`），`:6148` 抓取效果，`:6153` 传送到守卫身上，`PresentationBiomeN.lua:39` 抛掷 `ApplyForce`、`:43` 解除封锁 | 选目标对（P5 让 AI 任务以目标席运行，`:6120` 判断成立）；但 R2 冻住全员；访客单位被传送/抛掷时本席预测要接受大幅纠正；抛掷与解除封锁写在 `…ClearPresentation` 里 | P5（选目标） | 高 | 实机 L2 |
| R4 | 敌人“英雄在雾内才可被打” | 雾发射器 `MiniBossFogEmitter`（F 小首领，深度 4–6 强制出现的两种之一）；精英属性 `Fog`（`EnemyData.lua:485-489`） | `EnemyAILogic.lua:608-637`（`FogAI`：按与 `CurrentRun.Hero` 的距离 `SetUnitVulnerable`/`SetUnitInvulnerable`，`:618`/`:628`），附加 AI 由 `RoomLogic.lua:3587` 发起，从不调 `GetTargetId` | 只有发起时那一席（通常代表席）走进雾才可被打；席 2 单独在雾里打不动它 | 无 | 高 | 实机 L4 |
| R5 | 守卫假死：把英雄变成幼年并要求占点 | 提丰（Q_Boss01，主线 5.8） | `PresentationBiomeQ.lua:291-439`（`TyphonFakeDeathTransition`），`:334` 移动英雄，`:393` `ChronosPolymorphStun` 只给该席，`:421` 开始占点；`EncounterLogic.lua:2650-2712` 占点只认 `CurrentRun.Hero` | 只有 AI 当时瞄准的一席被变形、只有它能推进占点；其他席照常战斗，无法帮忙 | 无 | 高（需求矛盾） | 先问用户（§4 Q1），再实机 |
| R6 | 变形一席（换武器、禁原武器） | 赫卡忒（F_Boss01，主线 2.7）；克洛诺斯幼年变形同函数族 | `EffectLogic.lua:276-356`（`HecatePolymorphApply`，按 `victim == CurrentRun.Hero` 分支），`:466-504` 给英雄单位 `EquipWeapon` 变形武器并写 `MapState.EquippedWeapons`（`:474-476`），`:490-503` 禁用原武器与咒术武器 | 规则按受害席运行（触发器指名 `Victim`）；但原生访客单位现在只装法杖（D058-4、nativeinput），变形武器能否装上、能否采样未知；`MapState.EquippedWeapons` 是 P4 待定项、两席共用：变形期间另一席读到变形武器 | P1 上下文；P4 已随席 `HostilePolymorph`、`BlockWeaponFailedToFire` | 中高 | 实机 L3 |
| R7 | 世界演出中“给英雄无敌/免推/清效果/禁火”只给一席 | 所有守卫击杀演出（赫卡忒、斯库拉、刻耳柏洛斯、克洛诺斯、波吕斐摩斯、厄里斯、普罗米修斯、提丰）、小首领 `GenericBossKillPresentation`（野猪、塔罗斯、蛮兵、潜行者、卡律布狄斯）、提丰/克洛诺斯换阶段、斯库拉新歌 | `CombatPresentation.lua:2634`（封锁全员）/`:2683`（只给击杀者无敌）/`:2699`；`PresentationBiomeF.lua:78`/`:119-120`/`:139`；`PresentationBiomeQ.lua:1585-1591`、`:1596`；`PresentationBiomeI.lua:721-722`；`PresentationBiomeG.lua:1039` | 全员被 `AddInputBlock` 冻住，只有一席无敌：其他席在演出期间不能躲却能挨打（残留弹体、陷阱、持续伤害）；提丰换阶段只把一席移到演出位置 | 无 | 中 | 离线 O1 + 随 L1 读回 |
| R8 | 全世界时间倍率与模拟速度 | 克洛诺斯“时停”（`ChronosUltimate`）；普罗米修斯先见；提丰假死、扎格列欧斯死亡抗拒、最后一击演出 | `EnemyAILogic.lua:6403-6416`；`CombatLogic.lua:4611-4612`、`:4657-4658`（`HeroTeam` 组）；`PresentationBiomeP.lua:110`（`AddSimSpeedChange` 0.05） | 权威上英雄被减速，访客单位是否在 `HeroTeam` 组未知；访客的本席预测不知道减速，会持续被纠正 | 无 | 中 | 实机 L5 |
| R9 | 代表席任务在该席倒下后按“英雄已死”停摆 | 波吕斐摩斯落石、提丰入侵（Q 房间）、出口解锁、遭遇进行判定 | `RoomLogic.lua:5449-5452`（`PolyphemusBoulderManager`，落石总瞄准代表席，且该席死即停），`PresentationBiomeQ.lua:793`/`:865`/`:954`，`RoomLogic.lua:3048`、`:3102` | 发起时的代表席倒下（`down.lua` 置 `Health=0`）而其他席站着：落石/入侵停止，出口判定在该上下文里直接返回 | P5 只对敌人 AI 任务做了 `aiFollowLive`；`StagedAI`/`IsAIActive` 已覆盖 | 中 | 离线 O2 |
| R10 | 战斗中守卫台词从敌人 AI 任务里发起 | 克洛诺斯换阶段台词、提丰假死台词 | `PresentationBiomeI.lua:774`、`PresentationBiomeQ.lua:403`（都在 `StagedAI` 任务里 `PlayTextLines`） | P5 让 AI 任务以某席为上下文；若对话路线把“上下文是某席”判为该席私聊（D075 本地播放），台词只在该席窗口播放、权威等它推进 | dialog：Boss 开场/过场属共享（`docs/dialogue.md:12`），AI 任务来源未写明 | 中 | 离线 O4 |
| R11 | 世界位置触发只看代表席 | 房间距离触发（`DistanceTriggers`，F 20 处、I 24 处等）、遭遇等待接近、靠近才刷怪、异常占点挑战 | `RoomLogic.lua:4509-4541`、`EncounterLogic.lua:2976-2977`、`:589-590`、`:2602-2635` | 只有代表席走近才触发；席 2 走到触发点无事发生（守卫房的开场不依赖它，见 §2.1） | 无 | 中（多为非守卫） | 离线 O3 |
| R12 | 未仇恨敌人只被代表席唤醒 | 用 `AggroAI` 的敌人与小首领（树精、刺客、水灵、吸血鬼、拉弥亚等） | `EnemyAILogic.lua:2836`、`:2878`、`SafeZoneAI` `:213` | 席 2 靠近不惊醒它，被打才仇恨；之后 P5 选目标接管 | P5（仇恨后） | 低 | 不必测 |
| R13 | 击杀记录与掉落 | 所有守卫 | `CombatLogic.lua:5307-5310`（`BossKillerName` 后写者胜）；掉落 `ForcedReward = Mixer?BossDrop` | 掉落已按 D058-3 每席一份（perseat、P5 份额）；击杀者名只用于记录 | perseat、P5 份额 | 低 | 不必测（perseat 的 T2e 已覆盖） |
| R14 | 跨席伤害累计的阈值（D071 屏障） | 赫卡忒等有“连击破除”的守卫；所有阶段血线 | `EventLogic.lua:866`（`CheckComboBreakerDamageInWindow`）；血线截断 `CombatLogic.lua:1229-1235`、`:1505-1514` | 几席伤害在一个窗口内累加，越线/触发瞬移的那一下取决于到达顺序；是 3 类冲突点，不是错误 | 计算图（combatgraph） | 低 | 交 combatgraph，不单独测 |
| R15 | 只动镜头的 `PanCamera`/`LockCamera` 英雄 | 卡律布狄斯、鹰、提丰各演出、波吕斐摩斯抓取 | `EnemyAILogic.lua:6462`、`:6555`、`PresentationBiomeQ.lua:1984-2009` | 权威不做显示（D078），访客镜头由 P5 frame-all 决定 | P5 镜头 | 低 | 不必测 |
| R16 | 其余读 `CurrentRun.Hero` 的守卫招式 | 赫卡忒狼嚎/分身、斯库拉潮水陷阱与聚光灯、刻耳柏洛斯离场/入场、厄里斯油池/卡弹、提丰致盲、普罗米修斯先见的通知 | `EnemyAILogic.lua:6730`、`:5140`、`:5196`、`:6261`、`EncounterLogic.lua:2804`、`PresentationBiomeH.lua:388-475`、`EnemyAILogic.lua:6420-6450`、`EffectLogic.lua:1447`、`EnemyAILogic.lua:6693-6708` | 都在 AI 任务（P5 目标席）或触发器任务（受害/攻击席）里，或只作用于敌人；先见的 `ChargeManaWeaponFire` 是全局通知，任一席放蓄力技都触发，符合原意 | P1/P5 | 低 | 不必测 |

### 2.1 已确认没有问题的点

- **守卫开场**：`BossIntro`（`EncounterLogic.lua:1824-1968`）由房间事件驱动，不靠距离触发；台词走共享对话；全员冻结是对的。入场 `MoveHeroToRoomPosition` 只移动原版单位（P3 的 `StartRoom` 归原版单位那一席），访客在它旁边出生，可接受。
- **全员倒地才停**：`StagedAI` 每段开头读 `CurrentRun.Hero.IsDead`（`EnemyAILogic.lua:5605`）、`IsAIActive`（`:5783`）——P5 已改成只有全员倒地才停。
- **效果的施加/清除处理函数**：`HecatePolymorphApply`、`PolyphemusPlayerGrabApply/Clear`、`RootedApply`、`TyphonBlindEffectApply` 等都由引擎触发器以 `Victim` 指名调用，P1 切到受害席，`victim == CurrentRun.Hero` 分支对访客同样成立。
- **最终克洛诺斯的无限死亡抗拒**：`SessionMapState.InfiniteDeathDefiance` 是世界字段（P4 归世界），`CheckLastStand`（`CombatLogic.lua:2274-2276`）在受害席上下文里运行；访客没有 `LastStands`（局外成长未装），但无限抗拒绕过这个检查，所以每席都能抗拒。唯一问题是其中的 `ToggleCombatControl`（`:2284`）全局生效，归 R2。
- **击杀者**：击杀演出里 `local killerId = CurrentRun.Hero.ObjectId`（`PresentationBiomeF.lua:85` 等）在 `Damage` 作用域里取到的确实是击杀那一席。

## 3. 逐个说明

### 3.1 冥界

**赫卡忒（F_Boss01，`EnemyData_Hecate.lua`、`WeaponData_Hecate.lua`）**

- 阶段：`HecateStageTransition1/2`（`EnemyAILogic.lua:6299-6330`）只传送赫卡忒自己，没有作用于英雄的语句；召唤间奏 `BossStageTransition`（`EncounterLogic.lua:1996`）只做战斗文字与语音。
- 变形 `HecatePolymorph`：R6。命中后由引擎效果触发器调用 `HecatePolymorphApply`，切到受害席。该函数在受害席上做：结束冲刺类武器、换外观、按 `PolymorphPresentationData` 挑羊/猪/鼠（写档案 `GameState.PolymorphRecord`，世界）、给英雄加 `HostilePolymorphSpeed`、`HecatePolymorphEquipWeapons`。风险点：`EquipWeapon({ DestinationId = 访客单位, Names = { "WeaponMorphedBlink", "WeaponMorphedAttack" } })` 对原生访客单位是否生效、访客采样器（只认移动/Attack1/Attack2）能否触发变形攻击；`MapState.EquippedWeapons` 共用，变形期间另一席 `MapState.EquippedWeapons.WeaponLob` 一类判断会读到对方状态（`EffectLogic.lua:305`、`:308` 自己也读它）。
- 击杀演出 `HecateKillPresentation`（`PresentationBiomeF.lua:76-355`）：R7。全员封锁（`:78`），只给击杀者无敌、禁火（`:119-120`）、清效果（`:88`），`ToggleCombatControl`（`:139`）全局。演出中 `PlayTextLines`（`:317`）是共享对话。
- 风险：中高（R6），其余低。测：L3。

**斯库拉与塞壬（G_Boss01，`EnemyData_Scylla.lua`）**

- 组血条与阶段由 `MapState.GroupHealthWaiters` 驱动，世界状态；聚光灯（`EncounterLogic.lua:2804-2850`）只作用于塞壬；潮水陷阱 `FireFloodTraps`（`EnemyAILogic.lua:6261`）的 `MaxPlayerDistance` 在 AI 任务里读目标席，房间版由 `FloodManager` 发起，作用于世界。
- 新歌 `ScyllaNewSongPresentation`（`PresentationBiomeG.lua:1038-1127`）是开场台词的结束函数（`EnemyData_Scylla.lua:1542`），在对话发起者上下文里只给该席无敌约 25 秒（R7），期间对话冻结全员、守卫未开战，实际无害。
- 卡律布狄斯显形、奥德修斯召唤：只用英雄位置定生成点与镜头。
- 风险：低。不必测（随 R7 的离线机制一起覆盖）。

**刻耳柏洛斯（H_Boss01，`EnemyData_InfestedCerberus.lua`）**

- `CerberusStageExit/Enter`（`PresentationBiomeH.lua:388-475`）只移动、隐藏刻耳柏洛斯并向固定点发射；召唤段是世界遭遇。击杀演出 R7。
- 风险：低。不必测。

**克洛诺斯（I_Boss01，`EnemyData_Chronos.lua`、`WeaponData_Chronos.lua`）**

- `ChronosPhaseTransition`（`PresentationBiomeI.lua:704-930`）：R1 + R7 + R10。由 `StagedAI` 在 AI 任务里调用，上下文是当时的目标席。对该席做：无敌（`:721`）、清 `Inked`（`:745`）、第 2/3 阶段重置投石弹药（`:803-809`、`:839-845`）、**传送到新场地落点**（`:826`、`:862`）、第 3 阶段静音（`:838`）、播放待机动画并面向守卫（`:889-890`）、结束时镜头、解除封锁与无敌（`:920-922`）。世界部分：守卫回血与新血量、出生点切换、使魔与援军传送、镜头钳位换区（`:835`、`:871`）、第 3 阶段 `InfiniteDeathDefiance`（`:876`）。其他席：不传送、不无敌（但被 `:722` 的全局封锁冻住）。
- 时停 `ChronosTimeSlow`（`EnemyAILogic.lua:6403-6416`）：R8。`GameplaySetElapsedTimeMultiplier` 写 `SessionState.PlayerGameplaySlows` 并对 `HeroTeam` 组设倍率（`CombatLogic.lua:4657-4658`），持续 `TimeSlowDuration`（默认 10 s，`waitUnmodified`）。
- 击杀演出 `ChronosKillPresentation`（`PresentationBiomeI.lua:11-155`）调 `ChronosGigarosKillPresentation`（`:88`、`:157` 起）：击杀者被传送到演出点并抬高（`:185-200`），其他席不动；R7。之后结算画面（M0 已有 `screen close runclear`）。
- 风险：高（R1）、中（R8、R10）。测：L1、L5，离线 O4。

### 3.2 地表

**波吕斐摩斯（N_Boss01，`EnemyData_Polyphemus.lua`、`WeaponData_Polyphemus.lua`）**

- 抓取 `PolyphemusPlayerGrab`（`WeaponData_Polyphemus.lua:1025-1060`，`MaxPlayerDistance = 400`）→ `PolyphemusPickup`（`EnemyAILogic.lua:6039-6172`）：R3。抓英雄分支（`:6120` 起）：全局 `AddInputBlock`（`:6121`）、给该席加抓取免伤修正、清并封锁美狄亚之毒、施加 `PolyphemusPlayerGrab` 效果（`:6148`，触发 `PolyphemusPlayerGrabApply`，`EffectLogic.lua:550-585`：禁火、结束冲刺、`AddInputBlock "PolyphemusPlayerGrab"`，`PresentationBiomeN.lua:14`）、淡出、向上施力、**传送到守卫身上**（`:6153`）、免推；`AIPickupDuration = 3.5` s 后清效果，`PolyphemusPlayerGrabClearPresentation`（`PresentationBiomeN.lua:32-44`）里**抛掷**（`ApplyForce`，`:39`）并解除封锁（`:43`）。
  - 选目标：P5 让 AI 任务以目标席运行，`aiData.TargetId == CurrentRun.Hero.ObjectId` 对访客成立，抓的是对的人。
  - 问题：两道全局封锁冻住所有席约 4.5 s（R2）；访客单位被传送/抛掷，访客本地预测要接受权威纠正（pred 的对账阈值）；抛掷写在演出函数里，authlean 若按“只演出”换空操作会让被抓席停在守卫身上。
- 落石 `PolyphemusBoulderManager`（`RoomLogic.lua:5440-5470`）：房间线程，瞄准离代表席最近的落点、代表席死即停（R9）。
- 羊与吃羊回血：世界。击杀演出 `GenericBossKillPresentation`：R7。
- 风险：高（R3）、中（R9）。测：L2，离线 O2。

**厄里斯（O_Boss01）**：油池点燃 `OilPuddleOnHit`（`EnemyAILogic.lua:6420-6450`）在攻击者上下文里看该席的赫斯提亚祝福，正确；`ErisOilTransition`、卡弹演出只作用于厄里斯；击杀演出 R7。风险低，不必测。

**普罗米修斯（P_Boss01）**：先见 `PrometheusPostAttackForesight`（`EnemyAILogic.lua:6693-6708`）在 AI 任务里读目标席的 `MapState.ChargedManaWeapons`（P4 随席），等待的全局通知任一席都能触发；先见演出 `AddSimSpeedChange` 0.05（`PresentationBiomeP.lua:110`）是全世界模拟速度，约 0.4 s（R8，影响小）；记忆火焰过场只动镜头。击杀演出 R7。风险低，随 L5 的时间倍率读回顺带看。

**提丰（Q_Boss01，`EnemyData_TyphonHead.lua`；Q 区小首领眼、尾、臂）**

- 换阶段 `TyphonHeadStageTransition`（`PresentationBiomeQ.lua:1574-1770`，EM 版 `:1771`）：全员封锁（`:1585`），只给该席无敌、免推、取消蓄力、清全部效果（`:1587-1591`），只把该席移到演出位置（`:1596`），结束时只给该席重做“魔力护盾”祝福设置（`:1721-1724`）。R7。
- 假死 `TyphonFakeDeathTransition`（`:291-439`）：R5。把该席移到 50059、施加 `ChronosPolymorphStun`（触发 `ChronosPolymorphApply`，幼年梅变形，`EffectLogic.lua:390-433`）、开始占点挑战（`:421` → `EncounterLogic.lua:2650-2712`，进度只看 `CurrentRun.Hero` 是否在圈内）。挑战线程从转换函数 `thread` 出来，继承该席上下文。
- 入侵 `TyphonIncursionArmSlam/ArmFlick/TailImpale`（`:786-1000`）：房间线程，瞄准离代表席最近的点、代表席死即停（R9）。
- 致盲、炮击、召唤演出：只作用于提丰或只动镜头。击杀后 `SetupHeroForEnding` 归 P4（M0 5.9）。
- 风险：高（R5，需求矛盾）、中（R7、R9）。

### 3.3 小首领与特殊精英

| 小首领（遭遇） | 区域 | 特殊机制 | 风险 | 建议 |
| --- | --- | --- | --- | --- |
| 雾发射器 `MiniBossFogEmitter`；精英属性 `Fog` | F；精英属性随誓约出现 | `FogAI`：R4 | 高 | 实机 L4 |
| 树精 `MiniBossTreant` | F | `AggroAI`（R12）；可破坏树 `DestructibleTreeHit`（`EnemyAILogic.lua:358-362`）按攻击者判断，正确 | 低 | 不必测 |
| 刺客、水灵、水母、爬行者、吸血鬼、拉弥亚、弩手萨提尔、船长、捕鼠人、塔罗斯、龙、蛮兵、潜行者 | F–Q | 普通 `AggroAI` + 武器，P5 选目标接管；野猪、塔罗斯、蛮兵、潜行者、卡律布狄斯用 `GenericBossKillPresentation`（R7）；爬行者入场演出只移动原版单位（`PresentationBiomeG.lua:244`） | 低 | 不必测（R7 离线 O1 覆盖） |
| 金元素 `MiniBossGoldElemental` | O | `HideAndPeekAI`（`EnemyAILogic.lua:3100-3160`）先 `GetTargetId` 再按目标席距离躲藏，P5 覆盖 | 低 | 不必测 |
| 卡律布狄斯 `MiniBossCharybdis` | G | 触手阶段 `CharybdisTransition`（`EnemyAILogic.lua:6453`）只读英雄位置动镜头 | 低 | 不必测 |
| 提丰之眼/尾/臂 | Q | 尾 `ActivateFuse` 由受伤触发；击杀演出 R7 | 低 | 不必测 |
| Mati 催眠 `MatiHypnosis` | 效果数据 `EffectData.lua:856` | 全局封锁 + 把英雄走到最远出生点（`EffectLogic.lua:262-270`）：R2 | 中 | 随 M1 离线 O5 |

### 3.4 其他战斗

- **扎格列欧斯**（`BossZagreus01`，可选）：死亡抗拒演出 `ZagreusDeathDefiancePresentation`（`EventPresentation.lua:3869`）全局封锁 + 模拟速度，击杀演出 `ZagreusKillPresentation`（`CombatPresentation.lua:4596`）同 R7。非主线，不必单测。
- **梦境**（`DreamRunLogic`）：同一批守卫，只换血量倍率与开场（`…DreamRunIntro`），风险同正常守卫。
- **混沌试炼、Nemesis/赫拉克勒斯/伊卡洛斯/阿尔忒弥斯/雅典娜同行战**：战后靠近英雄的 AI（`EnemyAILogic.lua:5224-5330`）只用于对话前走位，低风险，不必测。

## 4. 需要新增的机制与修复（按根源三类）

### 4.1 需求矛盾（先请用户决定）

| # | 问题 | 原版语义 | 建议 |
| --- | --- | --- | --- |
| Q1 | 提丰假死的幼年变形与占点给谁 | 唯一的英雄被变形，独自占点 | 全员变形；占点进度按“任一在线存活席在圈内”推进（与 M3 同一规则） |
| Q2 | 雾发射器的“可被打”是单位全局属性，原版只问一个英雄在不在雾内 | 英雄进雾 → 敌人可被打 | 任一在线存活席在雾内即可被所有席打（引擎不支持按攻击者区分可被打） |
| Q3 | 世界演出（守卫击杀、换阶段、`BossIntro`）期间其他席怎么办 | 唯一的英雄被冻结且无敌 | 全员冻结、全员无敌、全员清效果，演出结束全员恢复 |
| Q4 | 克洛诺斯换阶段把谁搬到新场地 | 唯一的英雄 | 全员，按原版落点周围分散 |

### 4.2 原版机制不支持（引擎只有一个玩家）

| # | 机制 | 解决的风险 | 要点 |
| --- | --- | --- | --- |
| M1 | **每席输入封锁** | R2、R3、Mati、死亡抗拒 | 原版 `AddInputBlock`/`RemoveInputBlock`/`ToggleCombatControl`/`TogglePlayerMove`/`FreezePlayerUnit` 经注册表挂钩：在有席位主语的任务里，封锁记到该席（并入 `Game:SeatInputBlock`，原因 `stock:<名>`，进 snap2 `blk`）；在“C 全员”入口（M4）里对所有在线席。两条输入通道（`guest_input.lua:230`、`host_input.lua:153`）改查该席的封锁，不再查全局 `IsInputAllowed`。原生 `ToggleControl`/`ToggleMove` 对访客采样器是否生效先实测（L2 顺带读回） |
| M2 | **原生访客单位装任意武器、`MapState.EquippedWeapons` 随席** | R6 | nativeinput 任务的范围（D058-4）；P4 §11.11 的待定项在它之后改为随席 |
| M3 | **世界线程的距离通知改为任一席** | R4、R11、Q1、Q2 | 挂 `NotifyWithinDistance`/`NotifyOutsideDistance`/`…Any`/`…All`：参数里的单位是当前上下文的席位英雄、且任务没有席位主语（顶层发起的房间/遭遇线程、从不选目标的附加 AI）时，换成所有在线存活席的单位（“接近”用 Any，“离开”用 All）。敌人 AI 任务（已按 P5 选目标）不改 |
| M4 | **时间倍率进快照，本席预测按倍率推进** | R8 | 先读回访客单位是否在 `HeroTeam`、权威上的 `ElapsedTimeMultiplier`；`SessionState.PlayerGameplaySlows` 与模拟速度变化作为世界状态进 snap2，访客本地英雄按它缩放 |

### 4.3 实现缺口（现有机制没做完，或做法不通用）

| # | 机制 | 解决的风险 | 要点 |
| --- | --- | --- | --- |
| M5 | **“C 全员”入口与英雄原语扇出** | R1、R5（定后）、R7、Q3、Q4 | 与 P3 的 C/D 守卫白名单、P4 §11.10 的 `HERO_EVENTS` 同一机制：入口白名单（各守卫的 `…KillPresentation`、`GenericBossKillPresentation`、`ChronosPhaseTransition`、`TyphonHeadStageTransition(EM)`、`TyphonFakeDeathTransition`、`BossIntro`）；入口内对英雄的原语——`SetPlayerInvulnerable/Vulnerable`、`Add/RemovePlayerImmuneToForce`、`ClearEffect`（目标是上下文英雄）、`Teleport`/`MoveHeroToRoomPosition`（目标是上下文英雄，其他席在落点周围按席偏移）、`ReloadAmmo`——对每个在线席在该席上下文里各执行一次；输入封锁对全员（M1）。不按守卫写特例，白名单由本文 §2 R7 的出处生成并加漂移测试 |
| M6 | **代表席任务跟随存活席** | R9 | 顶层以代表席开始的任务，`resume` 时若该席已倒下或离线，按 D049 重新取代表席（把 P5 的 `aiFollowLive` 推广到所有代表席任务），计数 `repFollowLive` |
| M7 | **演出函数里的逻辑不得当空操作替换** | R3、R8 | 交 authlean：`PolyphemusPlayerGrabClearPresentation`（抛掷、解封锁）、`ChronosPhaseTransition`（整段）、`PrometheusForesightPresentation`（模拟速度）、`TyphonHeadStageTransition` 名字带 Presentation/Transition 但有写集；perseat 追踪器的“只演出”判定要把 `Teleport`/`ApplyForce`/`RemoveInputBlock`/`AddSimSpeedChange` 计入写集 |
| — | 对话路线识别 AI 任务来源 | R10 | dialog 判定“共享/私聊”时，敌人 AI 任务（P5 的 `SetAI` 标记）里的 `PlayTextLines` 一律共享，不以上下文席为说话者 |

## 5. 建议测试清单

原则（`docs/testing.md`）：前态全部由 CLI 写入或检查点恢复，一个动作，带超时轮询读回；访客相关跳转读回访客实际呈现（木偶数 >0、`viewGuard errors` 增量 0、本席误差）。下列实机测试**先在修复前跑一次**作为缺陷证据（预期失败项已标出），修复后同一脚本即验收。

### 5.1 实机（trio）

| # | 跳转 | 前态（CLI） | 动作 | 读回（预期） | 修复前预期 | 依赖 |
| --- | --- | --- | --- | --- | --- | --- |
| L1 | 克洛诺斯 1→2 阶段 | `trio reset new I_Boss01`（或 `cp:I_Boss01`）、`god all lock`、`trio boss hp` 到第一条血线上方、两席分别 `teleport` 到守卫两侧、**AI 目标固定为席 2**（新增测试包命令 `aggro force <敌人> <席>`） | `trio boss phase 2 --seat 1` | `trio wait boss phase >= 2`；转换期间两席 `InvulnerableFlags.ChronosPhaseTransition` 都为真、两席都被阻断；转换后两席都在 645921 附近（与守卫距离 < 600）、都无敌已解除、两访客木偶 >0 | 只有席 2 被传送、只有席 2 无敌（R1、R7） | M5、P5 合入 |
| L2 | 波吕斐摩斯抓取席 2 | `trio reset new N_Boss01`、`god all lock`、`teleport 2 near Polyphemus 200`、`aggro force Polyphemus 2`、**下一招固定为抓取**（新增 `boss weapon PolyphemusPlayerGrab`，写原版 `ForcedNextWeapon`） | 守卫自己的 AI 出招（轮询抓取效果出现） | 席 2 有 `PolyphemusPlayerGrab` 效果、位置在守卫上方；**期间 `trio input 1 1 0 0.6` 席 1 右移 ≥ 60**；效果清除后席 2 被抛出（x 增加）、两席都能移动；`seatInputBlock` 回到 none；席 2 本席误差回到阈值内 | 席 1 输入被拒 `stock input blocked`（R2）；另读回原生 `ToggleControl` 对访客采样器是否生效 | M1、P5 合入 |
| L3 | 赫卡忒变形席 2 | `trio reset new F_Boss01`、`god all lock`、两席 `teleport`；席 2 满血 | 新增测试包命令 `effect 2 HecatePolymorph --from Hecate`（原版 `ApplyEffect`，施加者为赫卡忒、数据取原版 `EffectData`/武器数据），由引擎触发器走原版 `HecatePolymorphApply` | `seatctx fields` 席 2 `HostilePolymorph=true`、席 1 nil；席 2 单位装上变形武器并可移动/变形攻击；席 1 的武器表与攻击不受影响；时长到后席 2 恢复法杖、`trio input 2` 的 Attack1 能打出 | 访客单位装不上变形武器或 `MapState.EquippedWeapons` 串席（R6） | M2（nativeinput） |
| L4 | 雾发射器席 2 在雾内 | `trio reset new <F 小首领房>`（遭遇 `MiniBossFogEmitter`）、`god all lock`、`env keep-one`、`teleport 1` 到远处（雾半径外）、`teleport 2 near FogEmitter 100` | `trio boss hp 90% --unit FogEmitter --seat 2` | `boss status --unit FogEmitter` 的 `invulnerable=false`，血量下降 | 仍无敌、伤害为 0（R4） | M3 或 Q2 决定 |
| L5 | 克洛诺斯时停 | `trio reset new I_Boss01`、`god all lock`、`boss weapon ChronosUltimate` | 守卫出招（轮询 `SessionMapState.ChronosTimeSlowActive`） | 两席单位的时间倍率（新增读回）都 ≈ 0.3；同样输入两席位移比例相同；席 2 本席误差 p95 不超阈值 | 访客单位不减速或本席误差飙升（R8） | M4 |
| L6 | 提丰假死 | Q1 决定后定 | — | — | — | Q1、M5 |

新增测试包命令（都只写原版字段或调用原版函数，不造过程）：`aggro force <敌人> <席>`（P5 选目标的确定性前态）、`boss weapon <武器名> [--unit]`（原版 `ForcedNextWeapon`）、`effect <席> <效果名> --from <单位>`（原版 `ApplyEffect`）、单位时间倍率读回。

### 5.2 离线（`tests/*.lua`，已安装原版脚本 + 真实 `hack/game.lua` 安装）

| # | 内容 | 依赖 |
| --- | --- | --- |
| O1 | 两席时运行原版 `GenericBossKillPresentation`、`HecateKillPresentation`：两席都进出无敌、都被阻断、都清效果；白名单与原版出处一致（漂移测试） | M5 |
| O2 | 原版 `PolyphemusBoulderManager` 在代表席（席 1）任务里运行，等待中席 1 倒下：继续瞄准并以席 2 为上下文，`repFollowLive` +1；全员倒下才停 | M6 |
| O3 | 原版 `DistanceTrigger`、`WaitForWithinDistance`、`TrackCapturePointChallengeProgressReal`：只有席 2 接近时触发（替身引擎的距离通知按 Any/All 判定） | M3 |
| O4 | 原版 `ChronosPhaseTransition` 的 `PlayTextLines` 在 P5 改过上下文的 AI 任务里：走共享对话，不走私聊 | dialog 合入 |
| O5 | 原版 `PolyphemusPickup` 抓席 2 分支、`MatiHypnosisApply`、`CheckLastStand`：封锁只落到受影响席；在 C 全员入口里落到全员 | M1 |

### 5.3 不必测

R12–R16、斯库拉、刻耳柏洛斯、厄里斯、普罗米修斯（除 L5 顺带）、普通小首领、扎格列欧斯、梦境、同行战：要么只作用于敌人或世界，要么在 P1/P5 已切到正确的席，要么只是镜头（D078 归客户端）。它们在 M0 主线的 T2 守卫跳转（boss 阶段、击杀、领材料）里会被顺带走到，读回失败再单独立项。

## 6. 实现状态（2026-12-02）

- Q1–Q4 由 lead 按 D081 定（全员变形、任一席推进占点；任一席在雾内即可被打；世界演出全员冻结/无敌/清效果；克洛诺斯换阶段全员传送、按落点分散）。
- M1：P7（`docs/seat-context.md` §12）。
- M3、M4、M5、M6：bossmp（`docs/seat-context.md` §15，`src/hack/seat_world.lua`、`seat_context.lua` 的世界任务）。离线 O1、O2、O3 在 `tests/bossmp_stock.lua`；实机 L1–L6 在 `tools/trio/live-bossmp.ps1`，全部通过（结果见 §15.7；L6 需要对手之誓前态）。
- M2（原生访客单位装任意武器、`MapState.EquippedWeapons` 随席）仍属 nativeinput；L3 只读回现状。M7 交 authlean。

## 附录：抽取方法

- 守卫/小首领引用的函数：对每个 `EnemyData_*`/`WeaponData_*` 文件取出全部引号中的大写开头标识符，保留在脚本里有 `function <名>(` 定义的，统计函数体内的模式（`CurrentRun.Hero`、`AddInputBlock`、`ToggleCombatControl`、`TogglePlayerMove`、`FreezePlayerUnit`、`SetPlayer*`、`AddPlayerImmuneToForce`、`LockCamera/PanCamera/FocusCamera`、`AddSimSpeedChange`、`SetThreadWait`）。
- 全局扫描：`Notify(Within|Outside)Distance…(…CurrentRun.Hero…)`（38 处，非调试文件）；`Hero.IsDead` 的停止判断（`EnemyAILogic`、`EncounterLogic`、`RoomLogic`、`PresentationBiome*`）；`Teleport/ApplyForce/MoveHeroToRoomPosition` 作用于英雄（35 处，按函数归类为入场/过场/战斗）。
- 抽取脚本是一次性的（未入库）；结论以上表逐条给出的原版行为准。
