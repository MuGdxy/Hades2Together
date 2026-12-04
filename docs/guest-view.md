# 访客视图 v2（guest view）

访客窗口只呈现权威世界：本地原版房间被“默认拒绝”门禁挡住，权威的 snap2/ev2（`docs/research/guest-render.md` §9）由木偶呈现。本席角色就是本地原版英雄（不冻结、无敌），由它做本席预测（见“本席预测”）。

每个 play 客户端都是访客视图（R1；D060-1 删除了非视图 play 与 `config.guestView` 开关）。

## 模块

| 文件 | 作用 |
| --- | --- |
| `src/hack/guest_gate.lua` | 门禁。整个地图加载路径（`OnAnyLoad`）按白名单走：`StartRoom`、`RestoreUnlockRoomExits`、Hub 的 OnLoadEvents 和 `DeathAreaRoomTransition` 都改走 `Gate.startRoom`；`SetupObstacle` 只保留外观；`LoadMap` 只给 `Gate.follow` 用。`Gate.REJECT`、`LOAD_REJECT`、`PLATFORM`、`INTERACT` 中的入口在门禁开启时拒绝并计数。`Gate.uninstall` 恢复全部原函数和会话标志。 |
| `src/hack/puppet.lua` | 木偶。unit=`SpawnUnit` 不 `SetupUnit`，仅当 `EnemyData`/`UnitSetData` 有此名；hero=`BlankObstacle`+`Melinoe_Mesh`；obj=本地 id 存在且 `GetName` 读回同名的地图对象才接管（`UseableOff`，移出 `ActiveObstacles`/`RoomRequiredObjects`/`LootObjects`），否则 `ObstacleData`/`LootData`/`ConsumableData` 有此名时 `SpawnObstacle(n)`，没有就用 `BlankObstacle`；proj=`BlankObstacle` 播放弹体图形，只做显示（D041 起按 snap2 弹体实体建、按快照插值放置、离开快照即销毁；只有事件知道的弹体按事件兜底）。全部隔离：无单位碰撞、`StopsProjectiles=false`、移出 EnemyTeam/HeroTeam、`UseableOff`、`SetInvulnerable`。 |
| `src/client/view.lua` | snap2/ev2 校验、缓冲、按 `time` 插值（渲染时刻落后最新快照 2 个周期）、事件按 tick 播放、本席对齐与偏差记录、`view-status.txt`。 |
| `src/client/connection.lua` | 有 view 时 hello 带 `view = 2`，`accept` 把 snap2/ev2 交给 view。 |
| `src/reload.lua` | 接线：首装时经 `rom.on_import.post` 在每个脚本导入后安装门禁（StartRoom 一定义就被替换）；热更新时旧模块 `uninstall`、新模块 `install` 到同一状态（计数保留）；每帧调用访客帧管线。 |
| `src/client/guest.lua` | 访客帧管线（可热更新）：20 Hz 网络步、跟随看门狗、`View.update` 与跟随、本席（本地手柄、对账、HUD）、`config.diagnostics` 时每 0.25 s 写 view-status.txt；新加载后先迁移各活状态（`src/migrate.lua`）。 |

### 门禁安装时机

`Gate.install` 幂等：每次脚本导入后都检查一遍目标，已定义且未包装的就包装，并在门禁日志里记一条带序号的 `installed <name> via <脚本>`。`Gate.startRoom` 第一次运行时记 `firstStartRoomSeq`。状态行 `gate ... installedBeforeStartRoom=true` 表示 StartRoom 包装的序号早于首次 StartRoom 且原版 StartRoom 调用 0 次。游戏日志同样有 `[H2T-gate]` 行可对照顺序。

### StartRoom 保留/拒绝

`Gate.startRoom` 只运行原版 StartRoom（`Content/Scripts/RoomLogic.lua` 1067–1342）中下表保留的段。保留：CameraWalls、StartRoom 输入块、`SetupHeroObject`、`SwitchActiveUnit`、`DisableRoomTraps`、`LoadSpawnPackages`、FadeOut/FadeIn、`SetupRoomArt`、镜头（clamp、LockCamera 英雄、HeroStartPoint、缩放）、`UpdateWeaponMana`/`RefillMana`、`ToggleCombatControl`/`ShowCombatUI`/`CheckDashOverride`。另加：英雄 `SetPlayerInvulnerable("H2TGuest")`、`SessionState.BlockSpawns/BlockHeroDeath=true`、清空 `DeferredUnitInitialization`。其余（统计、计时、RNG、RoomEvents、遭遇、出口、奖励、PostCombatEvents）全部拒绝。

| RoomLogic.lua 行 | 内容 | 处理 | 理由 |
| --- | --- | --- | --- |
| 1069-1078 | EncounterSpecificDataOverwrites, RunOverrides | 拒绝 | encounter and run data belong to the authority |
| 1080-1087 | RunDepthCache, BiomesReached, GameState.BiomeVisits/RoomsEntered | 拒绝 | persistent statistics (GameState) and run bookkeeping |
| 1089-1094 | dead-hero assert, RichPresence | 拒绝 | Steam presence is not part of the presentation |
| 1096-1106 | run timer blocks, ForceNextRoom/ForceNextEncounter | 拒绝 | run timer and room choice are authority state |
| 1110-1112 | CreateCameraWalls | 保留 | camera |
| 1114 | AddInputBlock StartRoom (removed below) | 保留 | input: hold controls while the hero is being set up |
| 1115-1120 | SetupHeroObject, ValidateMaxHealth/Mana on the first room | 保留 | local hero host (weapons, HeroTeam, light); the only stock unit setup a guest runs |
| 1122-1125 | UpdateWeaponHistory | 拒绝 | run history |
| 1127 | SwitchActiveUnit(hero) | 保留 | input goes to the local hero |
| 1129 | SetupPreActivatedEnemies | 拒绝 | would SetupUnit map-placed units into ActiveEnemies; also wrapped and counted |
| 1130-1132 | DisableRoomTraps (always, not only when the encounter asks) | 保留 | no local hazard may act |
| 1133 | AssignObstacles | 拒绝 | SetupObstacle of encounter obstacles (breakables, reward points); their state comes as obj |
| 1135-1141 | LoadSpawnPackages for the room encounters | 保留 | resources only, so unit puppets of this room render |
| 1142-1152 | cage reward, bounty and familiar packages | 拒绝 | not presented in this stage |
| 1154-1161 | HandleSecretSpawns, CheckChallengeSwitchItemValidity, StartRoomPreLoadBinks | 拒绝 | spawns secret doors/switches by local RNG |
| 1163-1167 | RestoreObjectStates, GatherRoomPresentationObjects | 拒绝 | run object state; presentation objects are not used |
| 1169-1178 | activate ExitDoors by RandomChance | 拒绝 | which doors exist is authority state; the view activates doors named in obj records |
| 1180 | ChooseNextRewardStore | 拒绝 | reward RNG |
| 1182 | FadeOut black (FadeIn in the camera section) | 保留 | camera |
| 1184-1193 | elite attributes, weapon StartRoomEvents | 拒绝 | encounter data and weapon RoomEvents |
| 1195-1199 | Start(Un)ThreadedEvents, GlobalRoomStartEvents, encounter StartRoom events | 拒绝 | RoomEvents |
| 1201-1202 | ApplyTraitSetupFunctions StartRoom/EnterRoom | 拒绝 | boons are not reproduced in this stage |
| 1204 | SetupRoomArt | 保留 | map art (footsteps, animation swaps) |
| 1206-1271 | biome timer, keepsake uses, EnteredBiomes | 拒绝 | run state and resources |
| 1273 | StartRoomPresentation reduced to camera: clamps, LockCamera(hero), HeroStartPoint, zoom, FadeIn | 保留 | camera; entrance functions, music and voice lines are left out |
| 1275-1276 | RemoveInputBlock StartRoom | 保留 | input |
| 1278-1282 | DistanceTriggers, GlobalRoomInputUnblockedEvents, RunEvents, RunTraitThreads, CheckAutoObjectiveSets | 拒绝 | RoomEvents and trait threads |
| 1282, 1305 | UpdateWeaponMana, RefillMana | 保留 | local hero mana so its stock attacks and casts work |
| 1285-1287 | Encounter SpawnDelay wait | 拒绝 | encounter |
| 1289-1292 | ToggleCombatControl(CombatControlsDefaults), ShowCombatUI, CheckDashOverride | 保留 | input: the local hero moves and attacks with stock controls |
| 1294-1303 | EncounterStartDistance wait | 拒绝 | encounter trigger |
| 1307-1341 | StartEncounter loop, AllEncountersCompleted, CheckInspectPoints, UnlockRoomExits, PostCombatEvents | 拒绝 | encounter, exits and RoomEvents |

### 地图加载路径保留/拒绝（RoomLogic.lua OnAnyLoad 174–257）

| 行 | 内容 | 处理 |
| --- | --- | --- |
| 128–145（OnPreThingCreation） | RandomInit、GameStateInit、RunStateInit、SessionMapStateInit、SetupMap、NarrativeInit、CodexInit | 保留（只补缺省值） |
| 140 | `DoPatches`（存档迁移：缓存、Patched* 标志、MetaUpgrade 布局） | 保留（D040：只改内存；其中写配置的 `SetConfigOption(EasyModeIncremented)` 另被 `Gate.PERSIST` 拒绝） |
| Main.lua:481（每帧） | `UpdateTimers` | 保留（D040：只推进内存中的 GameState/CurrentRun 计时。RunLogic.lua:2602–2690 里有画面的分支只有 TimedBuffKeepsake、ChaosTimeCurse 两个特质和 biome 计时器；`ActiveBiomeTimer` 由被拒绝的 StartRoom 计时段设置，不会触发。pred2 起本地英雄按本席配置重建特质（[协议](view-protocol.md)“本席配置”）：`TimedBuffKeepsake`（信物槽）与 `ChaosTimeCurse` 不在本地建，所以这两支也不会触发） |
| 178–179 | AudioStateInit、MapStateInit | 保留（每张图重建的表） |
| 181–198 | 清空本地登记表、Validate* | 保留 |
| 203–205 | `RunEventsGeneric(PreObstacleSetupEvents)` | 拒绝（`RunEventsGeneric` 只放行本地英雄的 `HeroData.SetupEvents`） |
| 207–217 | 预置对象 `SetupObstacle` | 改走只保留外观的版本：Activate、贴图、动画、`UseableOff`；不 AttachLua，不登记 |
| 225 | `CheckQuestStatus` | 拒绝（会完成预言） |
| 226 | `CheckProgressAchievements` | 拒绝（成就解锁） |
| 228–232 | 解除输入块、`LoadCurrentRoomResources` | 保留 |
| 233–237 | `RestoreUnlockRoomExits` / `StartRoom` | 改走 `Gate.startRoom` |
| 150, 243 | `StartNewGame`（没有 GameState 时） | 保留：进程没有读入存档（`/AllowSaveLoad=false`）时，它在内存中建立 GameState；保存一律被拒（实机发现：拒绝它会在 RoomLogic.lua:152 报错） |
| 248–252 | Hub `OnLoadEvents`（`StartDeathLoop` 等） | 整个列表拒绝（计数 `HubOnLoadEvents`），改走 `Gate.startRoom` 的 Hub 版本 |
| 253–254 | `DeathAreaRoomTransition` | 计数后改走 `Gate.startRoom` 的 Hub 版本 |

平台入口（引擎函数）：`UnlockAchievement`、`SetRichPresence`、`SendProgressionEvents`、`ClipEvent`、`SaveProfile`、`LoadCheckpoint`，全部拒绝并计数。保存与写盘入口见下文“访客隔离不变量（D040）”。交互入口：`RecordUse`、`UseLoot`、`UseConsumableItem`、`AttemptUseDoor`、`UseNPC`、`UseHealthFountain`、`UseShrineObject`、`UseEscapeDoor`、`DeathAreaSwitchRoom`、`SacrificeHealth`、`CheckAutoSprint`，全部拒绝。

### 跟随

`Gate.follow` 不调用 `CreateRoom`。它用 `RoomData[name]` 或 `HubRoomData[name]` 构造最小房间（Name、Encounter=`H2TGuestView`、CameraWalls、HeroUnitName、HeroStartPoint、Flipped=false），然后直接调原版 `LoadMap`，所以不会动 run 计数，也不会消耗 RNG。`LoadMap` 失败时恢复原来的 `CurrentRoom`。如果已经在目标图上，返回 `already`。其他来源的 `LoadMap` 一律拒绝，被拒的图名记在 `refusedMaps`。

跟随超时（审计 B #9）：`Gate.follow(state, g, name, now)` 记下开始时刻；访客帧管线（`client/guest.lua`）每帧先调 `Gate.watchFollow(state, g, now, config.followTimeout)`。加载超过 `followTimeout`（默认 20 s，低于进房屏障的 30 s）仍未返回时：计 `timeouts`、记 `lastTimeout=<图>@<时刻>/<秒>`、`error=timeout_<图>_after_<秒>s`、门禁日志 `follow timeout <图>`，结束 `following`，移除原版 `LoadMap` 输入块，并把这次的最小房间记录标为 `H2TFollowTimedOut`。该记录随即被 `Gate.stale` 判为过期，视图在下一帧按最新权威房间重新跟随（不会走 `already`）。超时后才返回的旧加载按令牌识别，不会结束新的跟随（计 `lateLoads`）。状态行 `gateFollow follows= following= already= error= timeouts= lastTimeout= lateLoads=`。`Gate.follow` 不带时刻时，第一次 `watchFollow` 开始计时。

### 状态行（view-status.txt）

只在 `config.diagnostics = true` 时写（发行默认关，dual/trio 测试包打开，D060-6）；门禁的状态行在 `src/hack/guest_gate_status.lua`。

- `gateRejected`：玩法入口拒绝次数，正常访客会话应全为 0。
- `gateLoadPath`、`gatePlatform`、`gateInteract`：加载路径、平台、交互入口的拒绝次数。每次换图，`CheckQuestStatus`、`CheckProgressAchievements`、`SetupObstacle` 都会按预期计数。
- 门禁转调原函数体：门禁开启时只有跟随的 LoadMap、本地英雄的 SetupEvents（RunEventsGeneric）和 UpdateTimers。离线测试 `tests/guest_gate_retail.lua` 用 debug 调用钩子统计其余原版函数对象被进入的次数，要求为 0。
- `gateSession`：BlockSpawns 和 BlockHeroDeath 的当前值。卸载时恢复为门禁设置它们之前的值。
- `viewGuard`：tick 和实例高水位、等待换房的帧、本席无坐标的帧、绘制错误（同一帧只报一次）、丢帧原因（staleTick、staleInst、inconsistentParts、duplicateKey、frameTooLarge、lateEvents、lateParts）。

### 视图边界

- tick 不能回退，包括无房间的加载帧。`room.inst` 也不能回退。
- 本地已在最新一帧的房间里、但渲染时刻还在旧房时，不发起跟随，也不绘制。
- 分片在 `reset`/重连时清空。各片的 room、time、ack、hud 必须一致；实体键跨片唯一；整帧实体不超过 `VIEW_LIMITS.frameEnts`=4096。违反任一条，整帧丢弃。
- 早于当前房间实例起始 tick 的 ev2，在到达时或播放时丢弃。
- 本席英雄没有成对的有限坐标时，不对齐，也不计算偏差。

### 席位标识

- 每个他席英雄木偶头上挂该席的名牌：`Nameplates.addLabel`，与原名牌同字体同样式，Attach 到木偶 Thing，OffsetY −164。
- 本席本地英雄挂本席箭头：`Nameplates.addArrow`，与原 nameplates 的 arrowOnly 一致，OffsetY −182。
- 显示名取自访客收到的 v1 `snap.heroes`，按 playerId 对应 snap2 的 `ent.s`。读不到名字就不挂，不猜。
- 名牌随木偶走：木偶销毁时一起销毁；改名时替换；`room.inst` 变化时随木偶重建；换图后连同木偶的 id 一起遗忘（场景卸载已销毁它们）。
- 读回：英雄的 `puppet` 行和 `ownHero` 行带 `labelId`、`labelAttachedTo`、`labelText`（URL 编码）、`labelKind`（label/arrow）、`labelExists`，以及引擎读回的 `labelDx/labelDy`（标签相对目标 Thing 的位置）。
- `view check` 断言：trace 的 snap2 带 `names` 时，每个在场英雄（含本席）都恰有一个标签挂在对应 Thing 上，文字等于显示名，且标签 Thing 不共用。

### 席位外观（D120，`src/client/appearance.lua`）

- 9 套原版外观（零额外美术）：`default`（原版默认 `GrannyTexture = ""`）与 `arachne_a`..`arachne_h`（`TraitData_Arachne.lua` 的 `Models/Melinoe/Melinoe_ArachneArmorA..H`），都是 `Melinoe_Mesh` 上的贴图，六把武器动作通用。
- 每席默认（`Appearance.SEAT_DEFAULTS`，第 n 席取 `((n-1) % 8) + 1`，不假定人数上限）：1 默认装+翡翠青、2 礼服 B+冰蓝、3 礼服 D+紫罗兰、4 礼服 A+绯红、5 礼服 C+金、6 礼服 E+橙、7 礼服 F+玫红、8 礼服 G+青柠。
- 优先级：该席英雄真的持有原版礼服 Trait（捡到阿拉克涅礼服）> CLI `appearance <席> <外观> [颜色]`（权威 `session.appearance`）> `config.seatAppearance` > 席位默认。权威把结果写进 snap2 `app[席] = { costume, color[, model] }`（空席 `false`）；没有 `app` 的旧快照，窗口按席位默认绘制。`model` 预留给同骨骼 GrannyModel 外观包（V5/V6），当前不发、收到也只计数不换模型。
- 每个窗口给本席本地英雄与他席英雄木偶：`SetThingProperty GrannyTexture`、`AddOutline`（与原版 `HeroData.Outline` 同不透明度/粗细/阈值，颜色为席位色）、可选脚底环（`config.seatRing`，`BlankObstacle` 带 `H2TView = true` 经门禁放行，Attach 到英雄，播原版 `RespawnCircle` 并着色）。本席英雄持有原版礼服 Trait 时不改它的贴图（原版 `SetupCostume` 的结果保留），只加描边与环。
- 幂等：每个 Thing 记录已施加的外观签名，签名不变就不再调用引擎；换图（`MapLoads`）只遗忘记录不销毁（场景已销毁，id 可能被复用）；同图换 `room.inst` 只销毁本模块生成的环；木偶离开快照时它的环一起销毁。
- 读回：view-status 的 `appearance targets=... textures=... outlines=... ringsMade=... traitKept=... list=<id:kind:seat:外观> failures=...` 行。
- 已知限制：原版在房间中途重设英雄贴图（Hex 暗面变身、`SetupCostume`）后，本席贴图要到下次进房/换外观才重施；十字路口本地模式的他席英雄由 `hub_local.lua` 呈现，本任务未接入。

### 本席对齐

加入后、以及每个权威 `room.inst` 的第一份 snap2，本地英雄瞬移到本席权威位置（`seatAlign` 计数），之后只记录本地与权威的距离（`seatDeviation`）。所有木偶用权威绝对坐标，没有相对 origin。

### 本席预测（`src/client/own_seat.lua`，§10）

**输入。** 访客本地英雄由本地原版引擎直接驱动（移动、冲刺、出招立即可见）。真实设备照旧经原版采样；CLI 输入走同一条原版采样路径：访客进程里同样有 v0.0.2 加载器的一席虚拟手柄采样器（`rom.data.h2t_sampler_*`/`h2t_active_*`，`hack/host_input.lua`）。访客没有会话，`Game:UpdateLocalPad` 把本地原版英雄登记为采样器的 owner（`Game.localPad`；房间就绪的判据是门禁在 `Gate.startRoom` 末尾设的 `room.H2TGuestStarted`），每帧更新；换图后采样器按原有流程撤销、在新房重新绑定。脚本样本在 `Play:step`（20 Hz）里同时 (a) 经 `Game:SubmitLocalPad` 提交给本地虚拟手柄（原版下一个采样批次采用，`padApplied` 为原生回执），(b) 作为同一步的输入帧带 `seq` 发给权威。没有脚本时照旧读 `IsControlDown` 发送。不发 SendInput 或窗口消息。前提与一席相同：`/AllowSaveLoad=false`，进程里没有接入其他手柄。

**本席配置。** 本地英雄按权威发来的该席配置（武器、特质及稀有度/等级）用原版函数重建，只保留移动/动作相关效果，见[协议](view-protocol.md)“本席配置”；读回 `ownConfig ... match=`。

**命令文件。** `<USERPROFILE>\Hades2Together\own-input.txt`：第一行 id，之后每行一段 `moveX moveY buttons seconds`（buttons 为 `protocol/actions.lua` 的任意掩码，如 Attack1=1、Attack2=2、Attack3=4、Rush=8、Use=16；段可短于 50 ms，按下边沿随下一帧的 `taps` 发出；原生不支持的位见[输入](input.md)“支持矩阵”）。新 id 替换正在执行的脚本；只有 id 表示停止。脚本结束时发一次全零样本释放。

**对账。** 每次发送记录 `seq` → 本地英雄位置（加上尚未平滑完的修正量）。每份对齐后的新 snap2：按 `ack[本席]` 取该 seq（没有就取之前最近的一条）的记录，误差 = 本席权威位置 − 记录位置。

| 情况 | 处理 |
| --- | --- |
| 误差 ≤ `ownDeadband`（默认 4） | 不动 |
| ≤ `ownSnapThreshold`（默认 96） | 在 `ownSmoothSeconds`（默认 0.1 s）内按帧线性移过这段误差（`Teleport` 到当前位置 + 本帧份额），计 `smooth` |
| 超过阈值，或 0.5 s 内权威对本席发过 `dmg`（可能被击退） | 立即移过误差（含未完成的平滑量），计 `snap` |
| 权威 `hud[本席].hp ≤ 0`（倒地）或本地菜单打开 | 原版 `AddInputBlock("H2TOwnSeat")` 暂停本地控制，每份新快照把英雄放到权威位置；条件结束即 `RemoveInputBlock`，计 `pause`（每次进入计一次） |

修正后，ack 之后的记录都加上同一误差，不会重复修正；ack 及之前的记录丢弃。修正量作用在当前位置上（= 权威位置 + ack 之后尚未确认的本地位移），不是把英雄拉回 ack 时刻。新的房间实例或重新对齐时记录清空。三个参数是 `config.lua` 可选项（`ownSnapThreshold`、`ownDeadband`、`ownSmoothSeconds`）。

**朝向（D044）。** 朝向是权威状态（snap2 英雄 `a`）。每次发送同时记录本地英雄的原版 `GetAngle`；对账时把按 `ack` 取到的记录朝向与权威 `a` 比较（取最短转角），超过 `ownTurnThreshold`（默认 20°）就把本地英雄从当前朝向转过这段误差（原版 `SetAngle` + `SetGoalAngle{CompleteAngle=true}`），计 `turns`；ack 之后的记录同样加上这段转角。出招方向本身两边按同一输入帧决定：带瞄准的帧在本地和权威都先把英雄转到瞄准方向（`hack/aim.lua`，见[输入](input.md)“出招方向”），没有瞄准时两边都按摇杆。状态行 `ownFacing`：本地与最新权威朝向、最近一次对齐误差 `angleErr`、样本数、中位/p95/最大、`turns`、阈值；其后是本进程的 `aimMode` 行（`UseMouse` 读回与设定次数）。注意：`Own.start` 每个新脚本 id 都清零统计，bots 每 0.1 s 换一个 id，所以 bots 运行中 `ownFacing` 只覆盖最近一段；每次出招的两边朝向对比用 bots 的 `aim.seats.2.local`（[两席自动打怪](bots.md)）。

**HUD。** 每份新快照把 `hud[本席]` 写进本地英雄表的 `Health/MaxHealth/Mana/MaxMana`（有变化才写），并调用原版 `UpdateHealthUI`（线程中）和 `UpdateManaMeterUI` 重绘。只写显示值，不调用任何伤害或死亡路径；本地英雄仍无敌，`BlockHeroDeath` 仍由门禁设置。`CurrentRun.Hero` 在门禁哈希例外中。

**状态行。** `ownSeat`：脚本 run id、本地位置、权威位置、ack、最近一次按 ack 对齐的误差 `err`、此刻本地与最新权威位置的距离 `errNow`、本次 run 的误差样本数与中位/p95/最大、smooth/snap/pause/skipped 次数、是否暂停、`steady`（脚本结束且 1 s 无输入）、三个参数、HUD 本地值与权威值。`ownInput`：脚本是否进行、手柄阶段 `pad`、提交与原生回执序号、输入到本地画面变化（`localLatencyMs`，本地位置第一次变化的帧）、到快照 ack（`ackLatencyMs`）、到权威位置变化（`authLatencyMs`，均在访客墙钟上测，后两者含下行），格式 中位/p95/最大/n。`ownStarts`：本次 run 每次从静止起步的 `seq@发送时刻`（`socket.gettime`），可与权威探针 `dual-authority.tsv` 的 `recv`/`moved` 行配对得出上行与权威生效时刻。

### 进房同步（D036）

D040 复审修复 R2：就绪标记按房间实例记录。`Gate.follow` 每次新建最小房间记录；视图在下一帧用 `Gate.bind` 把它绑定到发起跟随时的权威 `room.inst` 与流号 `view.stream`（`View.reset` 时加一）。`Gate.startRoom` 只有在 `Gate.CRITICAL`（`SetupHeroObject`、`SwitchActiveUnit`）全部成功时才写 `H2TGuestStarted = true`，否则写 `false`，计 `gateStart failed`，并在门禁日志报 `GuestStartRoom failed`。`Gate.started(g, name, inst, stream)` 要求名字、实例、流号都对上且初始化成功，`roomReady` 才发。本地记录未绑定到最新实例（启动时原版加载的记录，或同名地图的上一个实例）时，`Gate.stale` 成立，视图请求重新跟随同一张图，重新完成加载与 GuestStartRoom。

本地地图与最新 snap2 的房间相同时，`view.lua` 每帧调用 `view.onRoom(inst, name, g)`；`client/connection.lua` 在 `Gate.started(g, name)`（本地当前房间记录是该地图且 `GuestStartRoom` 已结束，`Gate.startRoom` 末尾设 `room.H2TGuestStarted = true`）成立后发送一次 `{ t = "roomReady", inst }`（`Client:sendRoomReady` 是唯一发送点，测试包包装它来延迟或丢弃）。不等本席对齐：权威挂起期间本席单位还没有生成，对齐在放行后进行。权威据此放行被挂起的 `StartRoom`，见 `docs/view-protocol.md`“进房同步屏障”。

### 动画推导（D041，`src/client/present.lua`）

快照只带状态（`docs/view-protocol.md`“状态与装饰”），访客按状态和原版数据表在本地推出片段。只在推导结果变化时调用 `SetAnimation`。

数据来源（随游戏版本走，不绑定 exe）：
- Lua 表（访客进程里原版脚本已加载）：`EnemyData[n]`（`DeathAnimation`、`DeathFx`、`StunAnimations`、`ActivateAnimation`/`SpawnAnimation`、`DefaultAIData`、`WeaponOptions`、`SwapAnimations`）、`WeaponData[w].AIData`、`HeroData.DamagedAnimation`。
- SJSON（Lua 表里没有）：`Content/Game/Units/Enemies.sjson`、`PlayerUnits.sjson`（`MoveGraphic`/`StartGraphic`/`StopGraphic`/`Thing.Graphic`，按 `InheritFrom` 继承）、`Content/Game/Weapons/PlayerWeapons.sjson`（`ChargeStartAnimation`/`FireGraphic`）。用 `rom.paths.Content()` 只读打开（`io.open(..., "rb")`），`present.lua` 自带的 SJSON 子集解析器解析一次并缓存；值为 `"null"` 视为没有。读不到时状态行 `present dataErrors=` 列出文件。

| 状态 | 数据字段 | 片段 |
| --- | --- | --- |
| `vx/vy` 由 0 变非 0 | `StartGraphic`（没有就 `MoveGraphic`） | 起步，引擎按动画 `ChainTo` 接移动 |
| 一直在动（含刚加入） | `MoveGraphic` | 移动 |
| `vx/vy` 由非 0 变 0 | `StopGraphic`（没有就待机） | 停步，引擎接待机 |
| 静止（含刚加入、动作结束后） | 单位 `Thing.Graphic`，否则 `DefaultAIData.IdleAnimation` | 待机 |
| 单位 `act.ph = charge/fire/recover` | 合并后的 `AIData.PreAttackAnimation`（或 `PreFireAnimation`）/`FireAnimation`/`PostAttackAnimation` | 前摇/攻击/收招 |
| 英雄 `act.ph = charge/fire` | `PlayerWeapons.sjson` 中 `act.w` 的 `ChargeStartAnimation`/`FireGraphic` | 蓄力/开火（法杖、冲刺、施法） |
| `act.ph = spawn` | `ActivateAnimation`/`SpawnAnimation` | 出生 |
| `hitT` | 单位 `StunAnimations.Default`；英雄 `HeroData.DamagedAnimation` | 受击 |
| `al` 由 true 变 false | `DeathAnimation` + `CreateAnimation(DeathFx)`（只在看到变化时放一次特效） | 死亡 |

取舍：`al = false` 优先；其余取原因 tick 最新的一个（`act.t0`、`hitT`、视图看到的最近一次速度变化的 snap2 tick），同 tick 时 动作 > 受击 > 移动。字段缺失（如 Mage 没有 `PostAttackAnimation`、`WeaponCast` 的 `FireGraphic` 为 null）时，该原因不产生片段，落到下一个。推导按 snap2 的 tick 顺序逐份执行（`View.derive`，与绘制帧率无关）；刚加入或重连时第一份快照就能推出当前片段（没有看到速度变化：直接移动或待机）。

兜底：`anim` 事件的片段若在该实体的推导表里（`Present.covers`），忽略（计 `covered`）；否则作为 `event-fallback` 播放，保持到推导结果下一次变化，按 `单位:片段` 计数（`fallbackClips`）。本席英雄仍由本地引擎播放，不推导。

读回：`present derived=<推导调用数> fallback=<兜底调用数> derivedShare=<推导占比> covered=… projCovered=… projFallback=… dataErrors=… fallbackClips=…`；每个 `puppet` 行加 `act=w/ph/t0`、`derived=`、`src=derived|event-fallback|none`、`cause=act|hit|move|still|death`、`field=`（片段所在的原版数据字段）、`proj=state|event-fallback`。

### 伤害数字（D041，`src/client/view.lua`）

伤害数字是由状态推出的呈现，两个窗口都用原版函数显示：

- **状态。** `View.derive` 按 tick 顺序处理每份快照时，`View.hpDrops` 比较同一房间实例中相邻两份快照里同一键的 `hp`：单位和他席英雄 `hp` 下降一次就是一个数字，伤害量 = 降幅。本席英雄看 `hud[本席].hp`。
- **显示。** 渲染括号推进到该快照时显示（`View.damageNumbers`）：
  - 木偶：原版 `DisplayDamageText(victim, { DamageAmount, IsCrit })`。`victim` 是以该类原版记录（`EnemyData[n]`/`ObstacleData[n]`，英雄为 `HeroData`）为 `__index`、`ObjectId` 为木偶 id 的表，所以 `SkipDamageText`、`HealthBarOffsetY` 等照原版生效。
  - 本席本地英雄：原版玩家伤害数字 `DisplayPlayerDamageText({ triggeredById, DamageAmount, IsCrit, PercentMaxDealt })`，与原版主英雄受伤的显示相同。
  - 两者都经原版 `thread` 运行，和原版呈现队列一样。
- **ev2 `dmg` 只作装饰或兜底。**
  - 记录 tick 落在某次下降的窗口（上一份快照 tick，本快照 tick］内：只把 `crit` 加到那个数字上（`covered`），不另显示。
  - 推导已越过记录的 tick、却没有任何下降覆盖它（例如 HP 在一个快照周期内被抬回）：按事件的 `amt` 显示一次（`event`）。
  - 每次掉血只有一个数字。
- **不出数字的情况。**
  - 键或房间实例的第一份快照（没有基线）。新 `room.inst` 时清空全部基线，所以换房帧不会报数字。
  - `hp` 上升（治疗）。
  - 离开快照后又回来的键：基线已遗忘。
  - `al = false` 或 `hp ≤ 0` 之后的任何变化：死者不再受击。打到死亡记录的那一次下降是致死一击，照常显示。
  - 本席 `hud.hp` 上一份为 0 时。
- **对敌人互伤不拦截。** 原版对敌人互伤按攻击者 `Groups` 拦截（`BlockDamageNumbersByGroups`），快照不带攻击者，所以视图不拦这种情况。
- **读回。**
  - 状态行 `dmgText seq= state= own= event= crit= covered= noPuppet= errors= recent=<键@tick:量:来源>`。
  - 测试探针 `tools/trace/view-probe.lua` 把访客进程内每次原版 `DisplayDamageText`/`DisplayPlayerDamageText` 调用（`call`）和视图的每个数字（`view`）追加到 `view-dmgtext.tsv`。
  - `python tools/trace/trace.py dmgtext <权威轨迹> <view-dmgtext.tsv> [--seat 2]` 用与视图相同的规则从轨迹算出每次下降，要求每次都恰有一个同量数字、没有多余和重复，且调用数等于数字数。
- **离线测试。** `tests/present.lua`“damage numbers” 各项和 `tests/test_trace_dmgtext.py`。

## 访客隔离不变量（D040）

访客为做本席预测必须运行原版本地英雄，原版在开火、图鉴等路径上会写内存中的 GameState。D040 起验收只看四条不变量；内存 GameState 的本地变化不判失败，也不再计算哈希（purge-1 删除了 `gateHash` 诊断）。

1. **零持久化。** 找法：扫描 Content/Scripts 全部 479 个脚本，收集脚本定义的函数名（4338 个），再列出所有未被定义、也不是 Lua 标准库的调用（大小写都算，共 320 个引擎名），按关键词逐个分类。脚本自己从不写文件，写盘只经过以下入口；Lua 中没有退出时或设置菜单的保存处理（设置菜单在引擎里）。`Gate.PERSIST` 全部拒绝并计数（`gatePersist ... total=`）：
   - `RequestSave`（RunLogic.lua:2717，9 处 Lua 保存请求都经过它）、`SaveCheckpoint`（引擎，2722）；
   - `Save`（SaveLogic.lua:207，引擎在保存时调用它构造存档表）、`savebinary`（引擎，SaveLogic.lua:244，唯一的序列化）；
   - `ValidateCheckpoint`（引擎）、`InvalidateCheckpoint`；`SaveProfile`（引擎，Debug.lua:646）；
   - `SetConfigOption`：只放行 `Gate.CONFIG_RUNTIME` 中纯呈现、运行时的选项（`FullscreenEffectGroup`、`UseOcclusion`、`ExclusiveInteractGroup`、`FlipMapThings`、`BlockGameplayTimer`、`ScreenEdgeIndicatorOpacity`、`LuaGCStepSize`、`GamepadCursorControl`、`ZeroMouseTether`、`SubtitleASubString`、`FreeFormSelect*`，以及原版 `GamepadNavigationDefaults`（UIData.lua:2562）里的全部名字：每次关闭界面时 `OnScreenCloseFinished`（UILogic.lua:658）都会把它们重置；其中 `FreeFormSelecSearchFromId`（原版拼写如此）和 `TooltipHideDelay` 是实机 run A 发现的，当时被拒 6 次，没有一次到达引擎）。依据：原版脚本在打开/关闭界面、进房或过场时设置它们，随后又改回去，它们都不是玩家设置项。其余一律拒绝并按名计数（`gateConfig refused=`），包括玩法写入（`EasyModeIncremented`：DoPatches、KillHero；`SprintAutoHold`：CheckAutoSprint）、玩家设置（`ShowGameplayTimer`、`TooltipShowDelay`）和调试项。
   引擎是否在退出时自行写配置，Lua 层看不到；实机用三个时刻的文件哈希读回。
   - 原版叙事：`PlayTextLines`、`PlayTextLine`（NarrativeLogic.lua:190/350，写 `TextLinesRecord`、`NPCInteractions`、语音记录并运行句末函数）在 `Gate.REJECT` 里，访客本地一律拒绝并计数。对话只按 snap2 `room.dlg` 画（`client/dialogue_view.lua`，D056，`docs/dialogue.md`）。
2. **零平台副作用。** `Gate.PLATFORM`：`UnlockAchievement`、`SetRichPresence`、`SendProgressionEvents`、`ClipEvent`（Steam 时间线）、`SaveProfile`、`LoadCheckpoint`。脚本里没有排行榜、云存储或统计类的引擎调用。`gatePlatform ... total=` 必须为 0。
3. **对权威只发允许的消息。** `Client.SEND` 白名单：`hello`（加入）、`in`（输入）、`roomReady`（就绪）、`boon`/`wallet`/`hub-quest`（选择或确认）。其他类型在进入 socket 之前就被拒绝并计数。状态行：`viewSend hello=1 in=… roomReady=… refused=none`。
4. **显示只来自权威。**
   - `Gate.LOCAL_SPAWN`：原版在本地生成玩法对象的函数（`WeaponLobAmmoDrop`、`CreateConsumableItem(FromData)`、`CreateLoot`、`CreateStackLoot`、`GiveLoot`、`DropMoney`、`SpawnObstacleOnProjectileDeath`、`ProjectileSpawnUnitOnDeath`），一律拒绝并计数。
   - 兜底 `Gate.SPAWN_WATCH`：包装引擎的 `SpawnObstacle` 和 `SpawnUnit`。木偶生成时带 `H2TView = true`（包装器会剥掉这个字段）。其余调用中，带 `AttachedTable` 或名字在 `ConsumableData`/`LootData` 里的障碍物，以及所有单位，生成后立刻隐藏（alpha 0、关闭碰撞、不可用）；障碍物在下一调度步销毁。状态行为 `gateLocal`。
   - 本席弹体：本地原版英雄开火产生的引擎弹体，属于预测显示。权威 ev2 `proj` 的 `o` 等于本席英雄键时，视图不再为它建木偶（计数 `ownProjSkipped`），所以不会重复显示。
   - 读回 `viewLocal`：本地可见玩法对象取自 `EnemyTeam`/`HeroTeam`/`ExitDoors` 分组，`LootObjects`、`ActiveEnemies`、`RequiredKillEnemies`、`MapState.ActiveObstacles`/`RoomRequiredObjects`，以及门禁记录的本地生成。每个都必须是本地英雄、木偶或视图接管的原生对象，否则列为 `foreign`。`subset=true` 表示“本地可见玩法对象 ⊆ 权威投影”。例外：本地英雄本身；本席弹体（引擎弹体没有 Thing id，不在枚举里）。
   - `view check` 断言：`viewLocal subset=true`，`gatePersist total=0`，`gatePlatform total=0`，`viewSend refused=none`；本席弹体不计入期望的弹体木偶。

复审其他修复：
- R3：`Gate.install`/`Gate.follow`/`Gate.lines` 先调用 `Gate.migrate`，补齐旧版状态缺少的字段（`follows`、`body`、`refusedLoads` 等），已有计数保留（`gateStart migrated=`）。包装器在闭包里保存原函数，卸载后被别处保留的包装器仍能调用原版函数体。
- R6：被接管的原生可破坏物关闭 `TriggerOnHit`（`SetLifeProperty`，与 EnemyAILogic.lua:6440 相同写法），本地弹体不会触发命中结算。权威报告 `broken` 后，再关闭 `StopsUnits`、`StopsProjectiles`，并设 alpha 0。puppet 行读回 `gStopsUnits`/`gStopsProjectiles`（`GetThingDataValue`）和 `gTriggerOnHit`（`GetLifeDataValue`），`view check` 对已破坏的原生对象核对这些值。
- R7：片段名能在该实体自己的原版数据（`EnemyData`/`ObstacleData`/`ConsumableData`/`LootData` 的记录，取两层内的字符串值）里找到才算已核验。已接管的原生对象只播已核验片段（否则计 `refused nativeClip`），也不接受 fx（`nativeFx`）。视图自建木偶可以播未核验片段，分别计 `clipsUnverified`、`fxUnverified`；弹体图形回退计 `graphicsUnverified`。
- R8：`View.reset` 同时清空 `pendingClip`、待跟随记录和 ui，并把流号加一。
- R9：席位名消失时移除他席名牌和本席箭头（`labelsDropped`）。

## 轨迹与回放（测试工具，`tools/trace/`）

轨迹文件：头一行 `H2T-TRACE 2 <seat> <起始tick> <maxPlayers>`，随后每条 = 4 字节大端毫秒时间戳 + 原 TCP 帧（4 字节大端长度 + Codec 字节）。不含 welcome。

```powershell
# 实机用常驻三实例（docs/trio.md）：trio enter <map> 让服务器换房，两名访客自动跟随。
.\tools\h2t.ps1 view synth <out|目录> --origin X,Y --door-id N [--scenario main|static|clips]
.\tools\h2t.ps1 view check <trace> <view-status.txt>   # 读回位置与轨迹（同一渲染时刻）的误差；状态里有 ownSeat 时也做本席断言
.\tools\h2t.ps1 view check own <view-status.txt>       # 只做本席断言（不需要轨迹）
.\tools\h2t.ps1 trio input <1|2> <x> <y> [seconds] [Attack1|Attack2] [aim <角度>]   # 本席一段输入（写该席访客的 own-input.txt）
```

`view-status.txt` 是访客 profile 下的状态文件（三实例：`<trio 根>\guest<席>\profile\Hades2Together\view-status.txt`）。驱动双实例包访客的 `view replay|stop|status|capture|input|script|anim`、控制页“访客视图回放”面板与 `tools/dual/capture.ps1` 随双实例拓扑删除（P3、D062-2）；离线回放见下。

回放走访客真实的 `tcp.lua` → `connection.lua` 路径；`tests/guest_trace.lua` 离线做同样的事（合成轨迹 → 帧字节 → 假 socket → `Client:poll` → `View.update`）。

## 实机得到的约束（2026-12-01）

- `SetInvulnerable` 只能对单位调用：对 `BlankObstacle` 调用时零售引擎在 `Thing::RunScriptAction` 访问冲突退出。障碍物木偶不受伤害，不需要它。
- 单位木偶的朝向用 `SetGoalAngle({ CompleteAngle = true })`；`SetAngle` 对未经 setup 的单位不生效（读回 `GetAngle` 不变）。障碍物（英雄木偶、弹体、奖励）用 `SetAngle`。
- 单位自己的片段会带根运动或转身（Brawler 的攻击前冲约 75 单位）。视图每帧比对单位 Thing 的 `GetLocation/GetAngle`，偏离权威姿态超过 0.5 就拉回（状态行 `corrections`）。
- 权威 `time` 是游戏时间，不与墙钟同速。视图用最近 20 份到达估计“权威秒/本地秒”的速率，渲染时刻 = 最少延迟的到达外推 − 2 个周期，且不超过最新快照（不外推，`starved` 计数）。渲染时刻在同一缓冲流内不回退（`renderHeld` 计数）：抖动的到达会让速率或锚点的估计变小，例如离线复现里一份新到达把速率从 1.0207 改成 0.9738，外推值从 11.7027 降到 11.6941，渲染括号从 tick 132 退回 131；而 `View.derive` 只向前推进，木偶的片段就属于比 `act` 新一份的快照（A3 中 `act=WeaponStaffSwing2/fire` 配 `WeaponStaffSwing3.ChargeStartAnimation` 的那个样本）。现在估计变小时保持上一帧的渲染时刻，推导所用的快照始终就是渲染括号的快照 a。新流（`View.reset`、时间回退清空缓冲）从头开始。
- `GetThingDataValue(Graphic)` 读到的是 Thing 的默认图形（英雄木偶为 `Blank`，Brawler 恒为 `Enemy_Brawler_Idle`），不随 `SetAnimation` 变化；当前片段只能读视图自己的记录。
- `StartFrameFraction`、`StartFrame`、`SpeedMultiplier` 传给角色 `SetAnimation` 都不报错；截图上看不出 `StartFrameFraction`/`StartFrame` 的效果（同参数多次结果不一），按“没有可用 seek”处理。
- 热更新（dual/trio reload）：`client/play.lua`、`client/connection.lua`、`authority/server.lua` 的活对象换成新类；访客帧管线在 `client/guest.lua`（网络步、跟随看门狗、视图、本席、诊断文件），同样随热更新生效。新加载后的第一帧，帧管线把视图、本席、木偶、出门提示和门禁状态按新模块的 `new()` 补齐缺的字段（`src/migrate.lua`，已有值保留）。只有 `src/reload.lua`（协调器本身）和 `src/main.lua` 的修改要重启。

## 验收读回（D038）

`view check <trace> [view-status.txt]` 用状态文件里的渲染时刻，把每个木偶的引擎读回（`GetLocation`、`GetAngle`、`IdExists`）与轨迹在同一时刻的插值比较，并核对片段与状态（D041：木偶的 `act` 等于轨迹在该帧的 `act`；`src=derived` 时木偶片段等于推导片段，且 `field` 非空，即片段来自该单位的原版数据；他席英雄 `cause=act` 时片段等于 `PlayerWeapons.sjson` 里该武器该阶段的字段，`--content` 可指定 Content 目录；`src=event-fallback` 时片段必须出现在该实体的 anim 事件中）、对象状态（门 locked/unlocked、奖励 present、可破坏物 intact/broken）和在场弹体集合（当前帧的弹体实体，加上从未进入快照、尚未 `pend` 的事件弹体；本席弹体除外）。输出带 `present`（推导占比）和 `sources`（此刻各来源的木偶数）。“丢掉全部 ev2 后推导结果不变”在离线测试 `tests/present.lua` 里证明。位置误差 > 1 或角度误差 > 1° 即失败。本席断言（状态有 `ownSeat` 行时）：稳态（`steady=true`）下 `errNow` ≤ 阈值，HUD 的 hp/mhp 本地值等于权威值（权威 `mmp` 非 0 时 mp/mmp 也要相等）。截图只作附件。

## 文案与语言（D065）

H2T 自己的上屏文字（出门投票提示与按钮、倒计时、结果、“（你）”、席位标签、对话投票行与集合提示等）都在 `src/ui/strings.lua`，每种语言一张表（至少 `zh-CN` 与 `en`，键与占位符一致，`tests/lang.lua` 检查）。`src/ui/text.lua`：

- `Text.get(key, ...)`：按本窗口原版 `GetLanguage({})` 取模板并 `string.format`；没有该语言的表或缺键时回退 `en`，再缺显示键名并计数。
- `Text.stock(key)`：原版文本键（奖励、祝福、对白行）用原版 `GetDisplayName` 取本窗口语言的字串。
- `Text.line()`：读回行 `uiText lang=<id> missing=<n> keys=...`（访客 `view-status.txt`、服务器 `status.txt` 的出门提示行之后）。

访客与服务器窗口用同一张表，窗口语言不同时同一投票各显示各的语言。原版文本框（`CreateTextBox`）的中文由原版 zh-CN 字体显示；ImGui 窗口由 Hell2Modding 加载的系统字体（`%SYSTEMROOT%\Fonts\msyh.ttc`，微软雅黑）显示中文。名牌显示的是玩家名，不是文案。

**已知缺口**（lead 2026-12-02，第 (3) 类，归 guestui 任务）：H2T 的 ImGui 窗口（出门投票的确认/取消按钮）只在 Hell2Modding 的 GUI 打开时才画，默认关闭，所以玩家默认只看到原版文本框里的投票提示、看不到按钮；ImGui 中文字体（msyh）也因此没有实机看到。改为原版样式界面后这一条失效。

