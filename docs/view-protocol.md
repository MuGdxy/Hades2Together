# 快照 v2 与事件流：权威端实现说明

固定接口见 [访客呈现研究 §9](research/guest-render.md#9-快照-v2-与轨迹格式lead-定稿后续实现的固定接口)。本文只记录权威端实现（`src/protocol/messages.lua`、`src/hack/world_view.lua`、`src/authority/server.lua`）与 §9 的差异和补充，以及测试工具 `tools/trace/`。

## 握手

- `hello` 增加两个可选字段：`view = 2` 表示客户端要 v2；`watch = true` 表示无席位只读连接。`Messages.hello(name, protocol, view, watch)`。
- 不带 `view` 的客户端照旧只收 v1 `snap`。带 `view = 2` 的连接每步先收 `snap`，再收 `snap2`（可能分片），再收自上一步以来的 `ev2`。
- `watch = true` 只在权威配置 `config.allowWatch = true` 时接受（默认 `false`，`tools/dual/prepare.ps1` 只给权威包打开）。watch 连接不占席位、不进 `Session`、不计入握手配额，最多 4 个；回复 `{ t = "welcome", protocol = 1, watch = true }`（没有 `playerId`）；它发来的任何消息都回 `error "watch connection is read-only"` 后断开。watch 连接收全部席位的 `ui` 事件；玩家连接只收 `s == 自己席位` 的 `ui`。

## snap2 与 §9 的差异

| 字段 | §9 | 实现 |
| --- | --- | --- |
| `ack` | `{ [1] = 880, [2] = 412 }` | 长度为 `maxPlayers` 的数组，空席为 `0`（Codec 没有稀疏数组和数字键对象）。 |
| `hud` | `{ [2] = {...} }` | 长度为 `maxPlayers` 的数组，空席为 `false`；有英雄的席为 `{ hp, mhp, mp, mmp }`。`mp/mmp` 取该席单位表的 `Mana/MaxMana`，没有则为 0。 |
| `room` | 必有 | 权威没有已加载房间（读图中、标题）时省略，`ents` 为空。对话状态 `room.dlg` 见下节“对话与选项投票”。`combat` = 本房遭遇存在且 `Completed == false`；`exits` = `room.ExitsUnlocked`。另有 `sync = "waiting" \| "running"` 与 `wait = { 席, ... }`（进房同步屏障，见下节；权威总是发送，校验时两者可省略以兼容旧轨迹，`wait` 出现时 `sync` 必须出现）。`tm`（bossmp M4）= 席位单位的世界时间倍率（原版 `GetPlayerGameplayElapsedTimeMultiplier` × 最低的 `MapState.SimSpeedChanges` 比例），只在小于 1 时发送，范围 [0, 1)；访客本席按它设置本地英雄的 `ElapsedTimeMultiplier`（`docs/seat-context.md` §15.5）。 |
| `part`、`parts` | 无 | 超过 `Codec.MAX_BYTES - 1024` 字节或 1024 个实体时按 `ents` 二分拆片，每片带 `part`（1 起）和 `parts`，并重复 `tick/time/room/ack/hud`。访客按同一 `tick` 合并全部分片。未拆分时不带这两个字段。 |
| 实体 `id` | 地图对象另给 | 所有实体都带原生 `id`（英雄、敌人也带，便于调试）。访客只对地图自带对象用 `id` 直接作用到本地对象。 |
| 实体 `sub` | 无 | `obj` 的种类：`door`、`loot`（`LootObjects`，祝福等奖励）、`pickup`（`MapState.ActiveObstacles` 中 `OnUsedFunctionName == "UseConsumableItem"` 的消耗品）、`breakable`（`GenusName == "Breakable"` 或带 `BreakableValueOptions`）。 |
| 实体 `st` | `"locked"` 等 | 门 `locked/unlocked`（`MapState.OfferedExitDoors[id].ReadyToUse`）；`loot`/`pickup` 为 `present`，消失即不再出现在 `ents`；可破坏物 `intact`，被毁后保留同一 `k`、最后位置和 `st = "broken"` 直到换房。 |
| `vx/vy` | 速度 | 由相邻两份 snap2 的位置差和权威 `_worldTime` 差得出（不是引擎速度）。 |
| `vis/sc` | 透明度/缩放 | 只在该对象被 `SetAlpha`/`SetScale` 调用过后出现，值为最后一次调用的 `Fraction`。 |
| `proj` 实体 | `c = "proj"` | D041 起弹体是 snap2 实体，见下节“状态与装饰（D041）”。 |
| `act`、`hitT` | 无 | D041：英雄和单位的当前动作、最近一次掉血的 tick，见下节。 |
| `own` | 无 | 本席配置（pred2，审计 B #1），只出现在发给该席连接的 snap2 第一片，见下节“本席配置”。 |

实体键 `k = "<inst>:<首见序号>"`：同一房间实例内，同一原生 id 只要还在快照中、且原版名字不变，就保持同一个键；id 离开快照后再出现，或被另一个原版名字的对象复用，会分到新键；`room.inst` 变化时序号从 1 重新开始。只在事件里出现、从未进入 `ents` 的 id（特效宿主等）也会分到键，访客找不到对应木偶时忽略即可。

## 本席配置（pred2，审计 B #1）

访客本地原版英雄是本席的预测，它要按**该席**的原版规则移动、冲刺、出招。权威把该席英雄的配置作为状态发给该席，访客用原版函数在本地英雄上重建（`src/gameplay/seat_config.lua`、`src/hack/own_config.lua`）。

`own = { s = 席, v = 版本, cfg = { w = 主武器, tr = { { n = 特质, r = 稀有度, l = 等级 }, ... } } }`

- **来源**：首席是原版 `CurrentRun.Hero`（`Game:PrimaryHero`），访客席是该席英雄表（`BoundGuestUnit`）。`w` = 原版 `WeaponSets.HeroPrimaryWeapons` 中英雄 `Weapons` 有的那一把；`tr` = 英雄 `Traits` 的每个实例（名字、`Rarity`、`StackNum`，等级 1 省略 `l`），排序后发送，最多 128 条。信物、武器形态在原版里也是特质，随 `tr` 走。最大生命、魔力已在 `hud[席]` 里，不重复。移动、冲刺、攻击相关的英雄字段（单位 Speed、冲刺速度、武器属性、蓄力段……）不复制：原版由武器与特质推出（`ProcessHeroTraitChanges`、`ApplyTraitUpgrade`、每房 `SetupHeroObject`），重建武器与特质即重建这些字段。
- **只发给本席**：snap2 每步只建一次、所有连接共用；`own` 由 `Server:sendView` 按连接加在第一片上，watch 连接和其他席收不到。
- **版本与发送**：权威每步读一次各席配置，内容（签名）变了版本 +1（`Config.track`）。每片 `own` 都带 `s`、`v`；`cfg` 只在该连接第一次、版本变化后第一份、以及每 `REFRESH` = 5 s 带一次（状态刷新）。为 `cfg` 预留 10 KB：snap2 按 `Codec.MAX_BYTES - 1024 - 10 KB` 拆片；万一仍超过上限，这一份只带版本并计 `cfgTooLarge`，下一份再发。
- **校验**（`Messages.validOwn`）：只允许 `s/v/cfg`、`w/tr`、`n/r/l` 这些键；名字为原版标识符（`^[%w_]+$`，1–64），`l` 为 2–99 的整数，`tr` 为稠密数组。
- **访客重建**（`Game:UpdateOwnConfig`，每帧；版本变了、本地英雄表换了或每 0.5 s 检查一次，房间已 `H2TGuestStarted` 且不在跟随中才动）：武器不同 → 原版 `EquipPlayerWeapon(WeaponData[w], { SkipPresentation, LoadPackages })`；特质按（名字、稀有度、等级）配对，多余或不同的用原版 `RemoveTraitData` 去掉，缺的用原版 `GetProcessedTraitData{ TraitName, Rarity, StackNum }` + `AddTraitToHero{ TraitData, SkipNewTraitHighlight, SkipQuestStatusCheck }` 加上。之后每个新房的原版 `SetupHeroObject` 照常在新单位上重做它们。
- **只保留移动/动作相关效果**（理由见 `seat_config.lua`）：
  - 不在本地建的特质：槽位 `Keepsake`（`TimedBuffKeepsake` 由 `UpdateTimers` 每帧计时，到点有自己的表现与次数）、`Spell`（咒术：召唤、蓄能和自己的范围效果）、`Mana`（魔力回复；该席魔力是权威状态 `hud.mp`），以及 `UpdateTimers` 直接驱动的 `ChaosTimeCurse`（到点 `SacrificeHealth`/`Heal`/移除特质）。状态行 `excluded=名字(原因)` 列出。
  - 本地副本只留 `Config.KEEP_SETUP` 里的原版 setup 函数（换武器、蓄力时间、动画替换、冲刺/闪避、本席 HUD 等）；其余（`CheckZeusManaSpawn`、`CheckDrinkSpawn`、`CheckDemeterStormSpawn`、`RandomFogSpawn` 生成物件或弹体，`PeriodicMark`、`CharmCrowd` 作用于敌人，生命/魔力/护甲回复与计时）从副本上去掉，原版每房 `ApplyTraitSetupFunctions` 就不会派发它们。状态行 `setupDropped=特质.函数`。
  - 本地命中类钩子（`OnEnemyDamaged` 等）不会触发：木偶不在 `EnemyTeam`、无敌、无碰撞；`DamageHero` 被门禁拒绝。本地英雄自己的弹体照旧是本席弹体例外（`viewLocal`）。
- **D040**：上述原版路径不存盘、不调平台。离线 `tests/own_config.lua`（已安装原版脚本 + 真实门禁）：重建、换稀有度/等级、换武器后 `Gate.PERSIST`/`PLATFORM`/`REJECT`/`LOCAL_SPAWN`/`INTERACT` 计数全为 0、引擎生成 0；`EquipPlayerWeapon` 内的 `thread(CheckQuestStatus)` 被门禁按加载路径拒绝 1 次（与每次换图相同）。
- **读回**：访客 `view-status.txt` 的 `ownConfig v= appliedV= match= weapon= localWeapon= traits= localTraits= excluded= setupDropped= applied= checks= weapons= added= removed= failed= waiting= errors=`；`match=match` 表示本地英雄的武器与（过滤后的）特质与权威一致。权威 `status.txt` 的 `ownConfig 席:v版本:武器,...`。
- **测试前态 CLI**（测试包）：`trio weapon 1 <武器>`（原版 `EquipPlayerWeapon`；访客席单位只有原生默认法杖，拒绝）、`trio trait <席> add <特质> [稀有度]`、`trio trait <席> remove <特质>`（该席上下文里原版 `GetProcessedTraitData` + `AddTraitToHero` / `RemoveTrait`）。

## 状态与装饰（D041）

快照只带玩法状态；动画在每个窗口本地播放。访客按状态和随游戏版本走的原版数据表推出片段（`src/client/present.lua`，规则见 `docs/guest-view.md`“动画推导”）。ev2 的 `anim`/`fx`/`proj`/`pend` 降为装饰兜底：全部丢掉，推导出的片段不变（`tests/present.lua` 的回放对比）。

| 类别 | 字段 | 来源（权威） |
| --- | --- | --- |
| 状态 | `x/y/a`、`vx/vy` | 见上表 |
| 状态 | `hp`、`mhp`、`al` | `ReadActors`。死去的敌人在 `ReadActors` 里立即消失（只读存活单位），所以权威在它离开后、收到它的死亡信号（`EnemyData[上一帧名字].DeathAnimation` 的 `SetAnimation`，或 `Damage` 把 `Health` 打到 0）时，用最后一帧的位置、同一个 `k`、`hp = 0`、`al = false` 继续放在 snap2 里 `WorldView.DEATH_HOLD` = 1.5 s（游戏时间，Thing 不存在则提前移除）。实机：原版先把单位移出 `ActiveEnemies`，紧接着下一 tick 前播放死亡片段。 |
| 状态 | `hitT` | 该实体最近一次 `hp` 下降时的 snap2 tick（相邻两份快照之间比较）；从未掉血则省略。 |
| 状态 | `act = { w, ph, t0 }` | 当前动作：`w` 武器名（`spawn` 时为单位名），`ph` ∈ `charge`/`fire`/`recover`/`spawn`，`t0` 开始的 snap2 tick。没有动作时省略。 |
| 状态 | `c = "proj"` 实体 | `k`（`<inst>:p<n>`，与 `proj` 事件的 `p` 相同）、`n`、`o`（发射者键）、`t0`（出生 tick）、`x/y`、`a`、`spd`、`rng`。 |
| 状态 | 门、奖励、可破坏物 `st` | 见上表 |
| 状态 | 界面 | `ui` 事件（每个机会只发一次，仍是唯一来源）、`hud` |
| 装饰兜底 | `anim` | 访客只在该实体的推导表里没有这个片段时播放（自定义 AI 直接点名的片段），保持到推导结果下一次变化。 |
| 装饰兜底 | `fx` | 照旧只在视图自建木偶上播放；死亡特效由状态推出（`DeathFx`）。 |
| 装饰兜底 | `proj`/`pend` | 键出现在任一缓冲快照里时忽略；只有出生和消失都落在两份快照之间的弹体才由事件画出，`pend` 结束。 |
| 装饰兜底 | `dmg` | 受击闪白；本席击退判断（`own_seat.lua`）。 |
| 语音字幕 | `speech` | D041/D065/D078：权威包装原版 `PlaySpeech`，捕获 `UseSubtitles ~= false` 且非 `/EmptyCue` 的有效语音路径 `cue`（只传 `/VO/...` 键，不传本地化译文），附带可选已追踪实体键 `e`、队列 `q`、`sub` 与颜色 `col`；当 `config.authorityPresentation ~= true` 时浅拷贝参数置 `UseSubtitles = false` 调底层 `PlaySpeech`，保留原版 `speechId`/`waitUntil`/`SpeechRecord` 时序同时不在权威窗口显示字幕。访客在视图模式下按 `e` 映射本地木偶/本席英雄 `Id`（找不到则全局 `nil`）调用原生 `PlaySpeech` 播放语音与本机语言字幕，`hub_local` 下丢弃不重复播；`DisplayTextLine` 传 `UseSubtitles = false` 由 `room.dlg` + `DialogueView` 独立呈现不冲突。 |

`act` 的来源：

- **英雄**（不在 `ActiveEnemies` 的单位）：原版引擎触发器 `OnWeaponCharging` → `charge`，`OnWeaponFired` → `fire`（`triggerArgs.name` 为武器名，`OwnerTable.ObjectId` 或 `triggeredById` 为发射者）。引擎不报告动作结束，所以 `fire` 保持 `WorldView.HERO_FIRE_HOLD` = 0.5 s 游戏时间，`charge` 最长 `CHARGE_MAX` = 3 s。
- **AI 敌人**：`SetAnimation` 包装器对 `ActiveEnemies[id]` 反查片段（`WorldView.classify`）：与原版 `GetWeaponAIData(enemy)`（`DefaultAIData` 合并当前 `WeaponName` 的 `AIData`）的 `PreAttackAnimation`/`PreFireAnimation` 相同 → `charge`，`FireAnimation` → `fire`，`PostAttackAnimation` → `recover`；`ActivateAnimation`/`SpawnAnimation` → `spawn`。`StunAnimations` 中的片段是受击（`act` 不变，受击由 `hitT` 表达）；`DeathAnimation` 是死亡（`al`）；`IdleAnimation`/`DisabledAnimation` 结束动作；其他片段（自定义 AI 直接点名）也结束动作，按 `单位:片段` 计数在 `game.worldView.custom`，访客照旧用 `anim` 兜底。
- 结束：被新动作替换；`recover` 阶段单位先停下、再开始移动；任何动作超过 `ACT_MAX` = 6 s；实体离开快照。

弹体实体的位置：发射时发射者的位置，沿 `a` 以 `spd` 前进（屏幕角度，y 向下），到 `rng` 停住。离开快照：`OnProjectileDeath`；或越过 `rng` 再加 0.25 s 的行程；或 `PROJ_MAX_AGE` = 8 s。本席英雄发射的弹体（`o` 为本席键）访客不画（本地原版英雄的预测显示）。

片段名不再作为状态出现在快照里，没有兼容字段。

## 进房同步屏障（D036）

权威加载新房后，原版 `StartRoom` 在调用 `SetupPreActivatedEnemies` 之前被挂起，直到所有在线访客报告已加载同一房间实例，再继续原版房间流程（地图预置敌人激活、遭遇、AI、伤害）。

- 访客 → 权威：`{ t = "roomReady", inst = <int> }`（`Messages.roomReady`/`Messages.validRoomReady`；只允许这两个字段，`inst` ≥ 1 的整数；席位由连接决定）。只有声明 `view = 2` 的玩家连接可以发；未声明 v2 的连接发来回 `error "roomReady requires view 2"`，格式错误回 `error "invalid roomReady"`（都不断开）；watch 连接发任何消息都按只读规则断开。
- 访客何时发（D036 的“已加载同一房间实例”）：收到该 `inst` 的 snap2、本地地图与之相同（`view.lua` 每帧调用 `view.onRoom(inst, name, g)`），且 `Gate.follow` 的加载完成、`GuestStartRoom` 结束（`Gate.started`：当前房间记录名字相同且带 `H2TGuestStarted`），每个 `inst` 一次。不要求本席对齐：权威端访客席单位要等首席输入绑定（`IsInputAllowed`），而原版 `StartRoom` 在屏障点之前已加了 `StartRoom` 输入块，到房间演出之后才移除，所以挂起期间席位单位不会出现（实机读回）。本席对齐照旧在放行、席位单位出现之后进行。
- 需要等待的席位（每个服务器步重算）：拥有本席、连接未关闭、声明 `view = 2` 的玩家连接。离线席位（D022）、watch、未声明 v2 的连接不阻塞；等待中掉线的席位随即不再阻塞。
- 放行：需要的席位都已对当前 `inst` 报告（原因 `ready`；没有需要的席位时为 `no guests`）；或超时（默认 30 秒，`config.roomSyncTimeout` 可改，原因 `timeout`，并记录缺席席位）；或玩家服务器关闭（信号，`Server:close`，原因 `server closed`）。D079：权威卡顿（读图、机器负载）不放开屏障；只有完全没有服务器步进超过 `config.roomSyncIdleSeconds`（默认 30 秒，保护值）才以 `server idle` 放开。`roomSync` 读回行带 `idle=`。没有玩家服务器（`Server.live` 未运行）时不挂起。
- 忽略：`inst` 未知（权威还没读到被挂起的房间）、旧 `inst`、重复、房间已在运行（`running`，例如房间运行中才加入的访客）。忽略计数在状态行 `messages=`。
- 挂起期间权威照常每 0.05 秒发送 snap/snap2/ev2，`room` 是新房间，`room.sync = "waiting"`，`room.wait` = 尚未就绪的席位。挂起中的协程每帧检查一次，放行时刻（`releasedAt`）在最后一个 `roomReady` 到达后最多一帧。

状态（`h2t.ps1 status`，权威 `status.txt`）一行：

```
roomSync phase=running inst=7 room=F_Combat01 ready=2@1733071234.512 wait=none startedAt=... startedTick=... decidedAt=... releasedAt=... releasedTick=... timedOut=false missing=none reason=ready timeout=30 holds=3 appeared=2@1733071236.104 messages=counted:1 activeEnemies=4
```

`appeared` = 放行后每个被等待席位的英雄第一次出现在权威快照中的时刻。

时刻是 `socket.gettime` 秒（与访客探针同一墙钟）。`dual status` 的 `authority.roomSync` 是这一行的字段；控制页实时区和双实例面板显示同样的信息（只读）。

### 屏障点的选择

- 原版 `OnAnyLoad`（`RoomLogic.lua` 180–236）在 `StartRoom` 之前已经做完 `MapStateInit`、清空 `ActiveEnemies`、延迟障碍物初始化，并移除 `MapLoad` 输入块。引擎对每个触发回调各开一个协程（`Main.lua` `dispatch`），所以挂起原版回调不影响本模组自己的 `OnAnyLoad`（`Game:OnMap` 登记房间，snap2 才有新房间）。
- 不能在 `StartRoom` 之前挂起：`LeaveRoom` 清空了 `Hero.ObjectId`，`SetupHeroObject`（`StartRoom` 内，1647 行）才绑定新地图的英雄；权威端访客席单位要等首席英雄和输入绑定后才生成（`hack/guest_input.lua`：`InputOwner` 需要 `hero.ObjectId`）。在此之前 snap2 没有访客席的英雄，访客无法对齐，屏障只能等到超时。
- 所以挂在 `StartRoom` 内 `SetupPreActivatedEnemies`（1128 行）之前：此时已执行 `SetupHeroObject`、`SwitchActiveUnit`，并加了 `StartRoom` 输入块与计时块；还没有激活任何地图预置单位、没有 `DisableRoomTraps`/`AssignObstacles`、没有开始遭遇。`Game:InstallRoomSync`（只在权威）包装 `StartRoom` 记下本次房间，再包装 `SetupPreActivatedEnemies`，只有参数是这次 `StartRoom` 的房间时才挂起（`RestoreUnlockRoomExits` 路径和其他调用不挂起）。挂起用原版 `wait`（协程让出），放行后继续原版 `StartRoom` 剩余部分。
- 挂起期间画面仍是 `LeaveRoom` 的黑屏淡出（`StartRoomPresentation` 才淡入），英雄在原版输入块下不能动。

## 跨图全员确认（D039）

规则、原版依据与 CLI 见 [exit-vote.md](exit-vote.md)。

- 访客 → 权威：`{ t = "exitVote", op = "start"|"confirm"|"cancel", door = <int>? }`（`Messages.exitVote`/`Messages.validExitVote`）。只允许这三个字段；`door` ≥ 1 的整数，只能和 `start` 一起出现（没有时权威取 id 最小的可用门）；席位由连接决定。在访客发送白名单（`Client.SEND.exitVote = "choice"`）。权威在下一个服务器步以该连接的席位调用 `Game:ExitVote`；格式错误回 `error "invalid exitVote"`，被拒绝回 `error "exitVote <op>: <原因>"`（都不断开）。
- snap2 `room.exit`（D041：提示是状态）。没有投票时省略；投票结束后同一房间实例内带 `res` 保留 3 秒（`ExitVote.SHOW_RESULT`）。

| 字段 | 含义 |
| --- | --- |
| `id` | 投票序号（权威会话内递增） |
| `door` | 门的原生对象 id（`MapState.OfferedExitDoors` 的键；地图自带对象，访客本地同 id） |
| `to`、`reward` | 可选预告：门后房间名 `door.Room.Name`、奖励 `door.Room.ForceLootName` 或 `ChosenRewardType`（原版资源名） |
| `initiator` | 发起席位 |
| `t0`、`deadline` | 发起时刻与到点时刻，权威墙钟秒（`socket.gettime`，与 `roomSync` 时刻同一时钟） |
| `left` | 本快照时的剩余秒数（0.1 s 精度）；访客以它为准往下数，不比较两端时钟 |
| `votes` | 长度 `maxPlayers` 的数组：`confirm`、`cancel`、`pending`（未表态）、`offline` |
| `res` | 只在结束后出现：`go`（全员确认）、`void`（作废）、`timeout`（到点传送并过门） |

## NPC 对话与主线投票（D056/D057/D063）

规则、原版依据与 CLI 见 [dialogue.md](dialogue.md)。

- 访客 → 权威：`{ t = "talk", op = "advance"|"vote", k = <1..8>? }`（`Messages.talk`/`validTalk`；`k` 只随 `vote` 且必须有；席位由连接决定）。在访客发送白名单（`Client.SEND.talk = "choice"`）。权威在下一个服务器步以该连接的席位调用 `Game:Talk`；格式错误回 `error "invalid talk"`，被拒绝回 `error "talk <op>: <原因>"`（都不断开）。
- snap2 `room.dlg`：列表，每个正在对话的席一项（D063 各自对话；`by` 交互者，`sh` 共享对话 D064）。每项：`id`、`name`、`by`、`src`、`n` 行号、`sp`/`key`/`raw`/`pt`/`box`/`nar` 这一行的说话者、文本键或原文、头像、框、旁白、`wait` = `advance`/`choice`/`none`、`ch` 选项键、`vote = { left, votes, res, dec }`（只在主线选择），`votes` 每席 `k`/`0` 未投/`-1` 离线）。没有对话时省略。校验 `Messages.validDialogue`。只带键，不带本地化后的字符串（D065）。
- `hud[席].blk`：权威阻断该席输入的全部原因（`Game:SeatInputBlock`，排序的字符串列表：`talk` 对话只阻断交互者本席、`cutscene`、`stock:<原版封锁名或 flag>` 原版封锁按席，P7 `docs/seat-context.md` §12）；`hud[席].bmv = true`：只封了攻击，仍可移动。有 `blk` 且没有 `bmv` 时访客本地英雄暂停在权威位置（`ownSeat pausedBy=blocked`）。不阻断时都省略。

## 访客原版界面状态与消息（guestui，D037/D041/D061-2/D065）

详细界面组件与验收见 [guest-ui.md](guest-ui.md)。所有界面驱动均作为快照状态发送（掉线重连后立即恢复，不再依赖一次性 `ev2 ui`），所有文案键都受 `validResourceName` / 固定枚举校验，绝不发送本地化文本（D065）：

- **Boss 血条**（`room.boss`）：存活的守卫/Boss 血条列表（最多 8 条，`Messages.validBossBar`），字段 `{ id, name, hp, mhp, arm?, marm?, sh?, st?, sts?, ph?, phs?, grp?, inv? }`。由权威 `WorldView.readBossBars` 从原版 `UseBossHealthBar` / 组血条 `UseGroupHealthBar` 读取；`name` 为原版 HelpText 键（`HealthBarTextId` 或单位名），访客直接用 `Text = bar.name` 交由原版引擎本地化。无活跃 Boss 时省略。
- **结算画面每席独立关闭**（`room.clear`，D061-2）：权威 `authority/run_clear.lua` 与 `hack/run_clear.lua` 接管原版 `OpenRunClearScreen`，快照字段 `{ id, kind = "underworld"|"surface"|"dream", time, shrine?, msg?, left?, closed = { "open"|"closed"|"offline", ... } }`（`Messages.validRunClear`）。打开时不启动倒计时；首个在线席关闭时启动 D039 倒计时（默认 `config.runClearSeconds = 30` s）；全部在线席关闭、超时或换房即结束并释放权威协程；离线席不阻塞。
  - 访客 → 权威：`{ t = "runClear", op = "close" }`（`Messages.runClear` / `validRunClearMsg`，在 `Client.SEND.runClear = "choice"` 白名单中），权威端与 CLI `runclear close` 调同一 `Game:RunClearClose` 函数（D037）。
- **每席祝福选择状态**（`own.boon`）：发给本席 snap2 第一片的 `own` 字段（分片第 2 片不带 `own` 时访客保留当前 `ownBoon` 不闪烁），字段 `{ op, loot, stack?, opts = { { n, r?, l?, rep? }, ... } }`（`Messages.validOwnBoon`）。重连后 `View.reset` 清空旧组件，下一份 snap2 的 `own.boon` 立刻重建原版祝福卡片。
  - 访客 → 权威：`{ t = "boon", op = "<scope>", choice = "<TraitName>" }`（`Messages.boon` / `validBoon`，在 `Client.SEND.boon = "choice"` 白名单中），权威端与 CLI `reward choose` 调同一 `StockReward.choose` 函数（D037）。
- **本地领奖演出信号**（`own.gr`）：单调递增序号 `{ seq, loot, n? }`（`Messages.validOwnGrant`）。权威在 `StockReward.choose` / 直接发奖后递增 `seq`，访客每个新 `seq` 仅播放一次本地纯视觉领奖演出（音效、震屏、色阶、`MelinoeBoonInteractPowerUp` / `ItemGet` / `ItemGetVignette`），零持久化与玩法副作用（D040）。

## 故事场景（M0 G12/G13，[story](story.md)）

- `room.fb = { by, form, ph }`：回忆房进行中（`hack/flashback.lua`）。`by` 扮演的席，`form` 形象（`Chronos`），`ph` = `on`（扮演中）| `back`（原版正在把扮演者换回）。
- `room.cr = { ph, el, dur }`：片尾房（`hack/credits.lua`）。`ph` = `finale` | `scroll` | `ended` | `done`；`el` 滚动已进行的游戏秒数；`dur` 时间表的滚动长度。

两者都是状态：窗口按它们换装、隐藏、滚动（`client/story_view.lua`），不进同步判定。

## ev2 与 §9 的差异

- 每条 `ev2` 只含同一 `tick` 的事件，`tick` = 产生事件时下一份要发的 snap2 的 tick。单条超过 32 KB（`WorldView.EVENT_LIMIT`，`MAX_BYTES` 的一半）或 1024 条时按 `list` 二分拆成多条同 tick 的 `ev2`。实测最大的一条出现在换房加载瞬间：1216 条事件、56.9 KB，其中 1198 条是 `fx/alpha`（55.6 KB，新地图对象的 `SetAlpha`），现在会拆成两条约 28 KB。
- `fx` 统一带 `op`：`create`（`CreateAnimation`，`name`、可选 `g` = `Group`）、`stop`（`StopAnimation`，`name`）、`alpha`/`scale`（`SetAlpha`/`SetScale`，`val` = `Fraction`，可选 `dur`）、`color`（`SetColor`，`color = {r,g,b,a}`，可选 `dur`）。有 `e` 时不带 `x/y`；没有目标 id 而有 `LocationX/LocationY` 时用 `x/y`。
- `anim` 来自 `SetAnimation`，`sp` = `SpeedMultiplier`（有才带）。`DestinationIds` 会展开成多条。
- `dmg` 来自包装后的 `Damage(victim, triggerArgs)`：`amt` = 调用前后 `victim.Health` 之差（大于 0 才发），`crit` = `triggerArgs.IsCrit`。
- `proj`：`CreateProjectileFromUnit` 的返回值（敌人 AI 的 `AIFireProjectile` 走这里）和引擎触发器 `OnProjectileCreation`（引擎武器，例如英雄法杖）都会产出，按 `ProjectileId` 去重；`p = "<inst>:p<序号>"`；`o` = 发射者键；`x/y` 是发射者当时的位置（不是弹体位置）；`a` = 参数里的 `Angle`，没有就取发射者朝向；`spd/rng` 来自 `GetProjectileDataValue(Speed/Range)`，读不到就省略。`pend` 来自 `OnProjectileDeath`。
- `ui`：来源是现有分席祝福的认领数据（`room.rewards[].claims[]` 的 `opportunity` 与 `grantOptions`），每个（席位，机会）只发一次。`kind` 目前只有 `boon`，`opts` 最多 8 项。
- 资源名（`n`、`clip`、`name`、`g`、`opts[]`）只接受 `^[%w_]+$` 且长度 1–64；不合法的事件在权威端丢弃并计数（`game.worldView.rejected`），不合法的实体名字省略 `n`。

## 包装与热更新

`world_view.lua` 在第一次产出 snap2 时（即第一个 `view = 2` 连接出现时）包装 `SetAnimation`、`CreateAnimation`、`StopAnimation`、`SetAlpha`、`SetScale`、`SetColor`、`Damage`、`CreateProjectileFromUnit`，并注册一次 `OnProjectileCreation`/`OnProjectileDeath` 与 `OnWeaponCharging`/`OnWeaponFired` 处理器（后两者是 D041 加的，旧状态热更新后也会补注册）。包装器先记录再以原参数调用原函数，返回原函数的全部返回值；记录出错用 `pcall` 吞掉，不影响原版。只有权威会话（`Game:ViewSnapshot` 检查 `Session.isAuthority`）会安装。

状态挂在持久的 `Game` 实例上（`game.worldView`）。热更新后，`Game:Step` 每次更新调用 `WorldView.adopt`：发现安装者是旧模块副本时，先用旧副本的 `restore` 把每个全局恢复成原函数（若别人又包了一层，旧包装器改为直通），再由新副本重新包装。引擎触发器无法注销，处理器每次调用都转给当前模块副本。

## ack 的近似

权威把客户端的 `seq` 交给 `Game:SubmitInput`，后者用自己的序号提交给原生采样器。服务端记录 (自有序号 → 客户端 seq) 对照表；`ack[席]` = 原生回执（首席 `hostInput.applied`，访客 `guestInputs[席].sequence`）已覆盖的最大客户端 seq。没有原生回执时退化为“权威已接受提交的最后一个客户端 seq”。原生回执表示采样批次采用了该序号，不等于该帧移动已经在快照位置上体现，可能早一帧。

重连（审计 B #4）：新连接的 seq 从 1 重新开始。权威在该席重新 `join` 时清空它的对照表，所以 `ack[席]` 从新连接第一条被原生采样采用的输入起、按新连接的编号报告（之前为 0）；状态行 `net seat=<席> ... ack=<seq> ackConn=<连接号>` 中 `ackConn` 总是当前连接的 `conn`。访客每次新建连接调用 `Own.reconnect`（清空记录、`sentSeq = 0`），并拒收大于本连接已发送最大 seq 的 ack（`future ack`，计数在 `ownNet futureAcks=`），本席对账从新连接的第一条 ack 起恢复，不必等到下一个房间。

## 输入帧的按下边沿 `taps`（审计 B #2）

输入帧可带 `taps`：自上一帧以来每个动作位的按下次数（长度 = 动作数 8，按 `protocol/actions.lua` 顺序，每项 0–15）；没有按下时省略。权威收到后按[输入](input.md)“短按”展开成依次的按键状态，每步只提交一个，按键变化等原生回执再提交下一个。所以 `ack[席]` 只覆盖已经提交给原生采样器的帧；同按键的连续帧合并为最新一帧（它的 seq 进对照表）。

## 传输与背压（审计 B #3）

`net/tcp.lua` 每条消息一帧排队，按序写出：

- 状态类（`Tcp.LATEST`：v1 `snap`、`snap2` 及其分片）：入队时，同类型、tick 更小、还没开始写出的帧被替换掉（已写出一部分的那一 tick 的全部分片保留）。对端读得慢或停读时，恢复后收到的是最新状态，不是越积越多的旧快照。v1 与 v2 同时发给视图连接的那部分重复，因此也只各占一份。
- 其余消息（`welcome`、`error`、`ev2`、各种回复、输入）按序必达，不丢。
- 每连接待发字节上限 `Tcp.MAX_PENDING` = 8 MB，只有必达消息积压到这个量才拒收（权威随即断开）；正常的事件流在下面的静默超时内远到不了。
- 读取：每次 `drain` 读到没有完整消息，或读满 `Tcp.READ_BYTES` = 1 MB，或用掉 `Tcp.READ_SECONDS` = 4 ms 为止（按字节/时间预算，不再是 16 条）。权威每步每连接最多保留 `Server.MAX_REQUESTS` = 64 条请求；超出时丢最旧的输入（停顿后只有最新采样有意义，计数 `inputsDropped`），其他请求回 `error "input queue full"`。
- 断线：只由该席的在线状态判定（D080，[network.md](network.md#上行流与在线状态d080)）：上行流（每个网络步至少一帧，没有业务帧时发 `up { tick }`）的最后到达距今超过 `presenceOfflineSeconds`（默认 10 s）时权威以 `heartbeat timeout` 关闭连接。停读但仍在发帧的访客不算失联（原来的“双向静默 `peerSilentSeconds`”已删除）。

最小流帧（D080）：访客 → 权威 `{ t = "up", tick = <int ≥ 0> }`（`Messages.up`/`Messages.validUp`，只允许这两个字段）。访客在一个网络步里没有发出任何别的帧时发它，使上行流连续；`tick` 是该连接收到的最新 snap2 tick。权威只记到达（在线状态），不入请求队列、不回复；格式错误回 `error "invalid up"`。

权威状态行（`status.txt`）每个入座连接一行（`idle` = 距该席最后一帧到达的秒数），外加最近关闭的连接和每个名册席的在线状态（D080）：

```
net seat=2 tick=812 conn=5 firstSeq=1 seq=930 ack=928 ackConn=5 pending=0 peak=196608 replaced=388 read=93120 sent=4410112 inputsDropped=0 idle=0.00 closedBefore=1
netClosed 2:4:closed@1733071234.512
presence seat=2 state=online reason=joined since=1733071235.002 last=1733071275.951 gap=0.049 maxGap=0.412 frames=820 transitions=5 trail=... longGaps=none
```

## 轨迹文件（录制器）

格式（lead 定稿）：

```
H2T-TRACE 2 <seat> <起始tick> <maxPlayers>\n
然后逐条：uint32 BE 接收时间(ms，相对第一条记录) + uint32 BE 长度 + Codec 字节
```

- 录制器是 watch 连接，不记录 welcome；`<seat>` 是 CLI 指定的回放视角（默认 2），`<maxPlayers>` 取第一份 snap2 的 `#ack`。从第一份 snap2 开始记录。回放器收到 hello 后按头部自己合成 welcome。
- `ui` 等按席事件保留全部席位，访客只处理 `s == 自己席位` 的。

命令（权威需 `allowWatch`，默认端口 27780）：

```powershell
.\tools\h2t.ps1 trace record <秒数> <输出文件> [seat]
.\tools\h2t.ps1 trace info <文件>
texlua tools/trace/fight.lua <控制目录> <秒数> [seat]   # 测试用：该席英雄走向最近敌人并挥杖（真实输入）
                                                    # seat 1 写权威的 commands.txt；seat 2 写访客的 dual-input.txt
```

`trace.ps1` 只按 texlua 的退出码判断成败，并滤掉 MiKTeX 的“未检查更新”提示。录制中途连接被关闭（例如 `dual stop`）时录制器保存已收到的部分并正常结束。

`trace info` 打印头部字段、帧数与时长、tick 范围、各消息数、最大帧与 snap2 中位/最大字节、各类实体（按键去重）计数、每个门的状态序列、奖励首次出现的 tick、各事件计数，以及按单位名字分组的 `anim` 片段、`fx` 名字、`dmg` 次数和 `proj` 名字（事件在读完整个文件后按键归属，出生动画先于单位进入快照也能归到该单位），最后一行 `maxFrame` 给出最大帧的类型、tick 和按种类的条数与字节数。

控制页“快照 v2 轨迹（测试工具）”面板：`录制轨迹` 在后台录到 `%USERPROFILE%\Hades2Together\traces\trace-<时间>.h2tt`（`POST /api/trace/action?op=record&seconds=N&seat=S`），`列出轨迹` 显示最近 10 个及最新一个的 `info`（`GET /api/trace`、`GET /api/trace?name=...`）。

## 文本与语言（D065）

协议里不传任何已本地化的字符串，界面语言是每个窗口自己的资产选择（`docs/trio.md` “界面语言”）。现状审计（2026-12-02）：

| 发给访客的字符串 | 内容 | 校验 |
| --- | --- | --- |
| snap2 `room.name`、`room.exit.to`、`room.boss[].name`、`room.clear.msg`、实体 `n`、`act.w`、`own.cfg.w`、`own.cfg.tr[].n/r`、`own.boon.loot`/`opts[].n/r/rep`、`own.gr.loot/n` | 原版资源/数据名（地图、单位、Boss 文本键、结算文案键、武器、祝福、稀有度） | `validResourceName`：`^[%w_]+$`，≤64 |
| snap2 `room.exit.reward`、ev2 `ui.opts[]` | 原版奖励/祝福名 = 原版文本键 | 同上；窗口用 `Text.stock`（原版 `GetDisplayName`）取本语言字串 |
| ev2 `anim.clip`、`fx.name/g`、`proj.n` | 原版动画/特效/弹体名 | 同上 |
| 实体 `k`、`o`，`ui.op` | 实体键、领奖机会 | 专用格式 |
| `c`、`st`、`sub`、`act.ph`、`sync`、`exit.votes[]`、`exit.res` | 枚举 | 固定集合 |
| snap2 `names[]`、`hello.name` | 玩家名（用户数据，不是原版文本，任何文字都可）。`names[席]` 取自名册（该席的玩家名），英雄不在房间或读不到（过门）、席位离线时都保留；空席为 `false` | `validPlayerName` |
| snap2 `app[].costume`、`app[].model` | D120 席位外观：外观目录 id（`default`、`arachne_a`..`arachne_h`）；`model` 为预留的同骨骼 GrannyModel 包路径（当前不发） | `validResourceName` / `validAssetPath` |
| `error.reason` | 诊断码（只写日志，不上屏） | — |

所以现状已经满足“只传键”，本任务没有改协议字段。改动在呈现端：出门投票提示原来把奖励键原样显示、把英文写死在代码里，现在每个窗口按本窗口语言取 H2T 文案表（`src/ui/strings.lua`）并用原版本地化解析奖励键。对话快照（dialog 任务，D063）同样只传 textLines 名与行键（原版 `Cue` id），访客用原版 `GetDisplayName` 取本语言字串。

离线检查 `tests/lang.lua`：样例 snap2/ev2 的每个字符串字段（玩家名除外）换成本地化字符串（“宙斯的祝福”、“Zeus Upgrade”）都必须校验失败；`src/` 里所有原版文本框 `RawText` 与 ImGui 标签只能来自文案表或玩家名。

