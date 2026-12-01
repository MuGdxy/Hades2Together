# 访客视图 v2（guest view）

访客窗口只呈现权威世界：本地原版房间被“默认拒绝”门禁挡住，权威的 snap2/ev2（`docs/research/guest-render.md` §9）由木偶呈现。本席角色就是本地原版英雄（不冻结、无敌），预测与对账留给下一个任务。

启用：play 客户端的 `config.guestView = true`（`config.lua` 默认没有此项，即关闭；`tools/dual/prepare.ps1 -GuestView` 在访客副本中设置）。

## 模块

| 文件 | 作用 |
| --- | --- |
| `src/hack/guest_gate.lua` | 门禁。整体替换 `StartRoom`（及 `RestoreUnlockRoomExits`）为 `Gate.startRoom`；包装 `Gate.REJECT` 中的入口，门禁开启时拒绝并计数；`Gate.uninstall` 恢复全部原函数。 |
| `src/hack/puppet.lua` | 木偶。unit=`SpawnUnit` 不 `SetupUnit`；hero=`BlankObstacle`+`Melinoe_Mesh`；obj=本地同 id 地图对象直接驱动，否则 `SpawnObstacle(n)`；proj=`BlankObstacle` 播放弹体图形，只做显示。全部隔离：无单位碰撞、`StopsProjectiles=false`、移出 EnemyTeam/HeroTeam、`UseableOff`、`SetInvulnerable`。 |
| `src/client/view.lua` | snap2/ev2 校验、缓冲、按 `time` 插值（渲染时刻落后最新快照 2 个周期）、事件按 tick 播放、本席对齐与偏差记录、`view-status.txt`。 |
| `src/client/connection.lua` | 有 view 时 hello 带 `view = 2`，`accept` 把 snap2/ev2 交给 view。 |
| `src/reload.lua` | 接线：首装时经 `rom.on_import.post` 在每个脚本导入后安装门禁（StartRoom 一定义就被替换）；热更新时旧模块 `uninstall`、新模块 `install` 到同一状态（计数保留）；每帧 `View.update`，每 0.25 s 写状态；视图启用时不画名牌副本。 |

### 门禁安装时机

`Gate.install` 幂等：每次脚本导入后都检查一遍目标，已定义且未包装的就包装，并在门禁日志里记一条带序号的 `installed <name> via <脚本>`。`Gate.startRoom` 第一次运行时记 `firstStartRoomSeq`。状态行 `gate ... installedBeforeStartRoom=true` 表示 StartRoom 包装的序号早于首次 StartRoom 且原版 StartRoom 调用 0 次。游戏日志同样有 `[H2T-gate]` 行可对照顺序。

### StartRoom 保留/拒绝

逐段理由见 `Gate.START_ROOM`（行号对应 `Content/Scripts/RoomLogic.lua` 1067–1342）。保留：CameraWalls、StartRoom 输入块、`SetupHeroObject`、`SwitchActiveUnit`、`DisableRoomTraps`、`LoadSpawnPackages`、FadeOut/FadeIn、`SetupRoomArt`、镜头（clamp、LockCamera 英雄、HeroStartPoint、缩放）、`UpdateWeaponMana`/`RefillMana`、`ToggleCombatControl`/`ShowCombatUI`/`CheckDashOverride`。另加：英雄 `SetPlayerInvulnerable("H2TGuest")`、`SessionState.BlockSpawns/BlockHeroDeath=true`、清空 `DeferredUnitInitialization`。其余（统计、计时、RNG、RoomEvents、遭遇、出口、奖励、PostCombatEvents）全部拒绝。

### 本席对齐

加入后、以及每个权威 `room.inst` 的第一份 snap2，本地英雄瞬移到本席权威位置（`seatAlign` 计数），之后只记录本地与权威的距离（`seatDeviation`）。所有木偶用权威绝对坐标，没有相对 origin。

### 进房同步（D036）

本地地图与最新 snap2 的房间相同时，`view.lua` 每帧调用 `view.onRoom(inst, name, g)`；`client/connection.lua` 在 `Gate.started(g, name)`（本地当前房间记录是该地图且 `GuestStartRoom` 已结束，`Gate.startRoom` 末尾设 `room.H2TGuestStarted = true`）成立后发送一次 `{ t = "roomReady", inst }`（`Client:sendRoomReady` 是唯一发送点，测试包包装它来延迟或丢弃）。不等本席对齐：权威挂起期间本席单位还没有生成，对齐在放行后进行。权威据此放行被挂起的 `StartRoom`，见 `docs/view-protocol.md`“进房同步屏障”。

### 动画

只在片段改变时调用 `SetAnimation`。他席英雄在收到第一个 `anim` 事件前，按权威速度 `vx/vy` 是否非零在 `MelinoeRun`/`MelinoeIdle` 间切换。

## 轨迹与回放（测试工具，`tools/trace/`）

轨迹文件：头一行 `H2T-TRACE 2 <seat> <起始tick> <maxPlayers>`，随后每条 = 4 字节大端毫秒时间戳 + 原 TCP 帧（4 字节大端长度 + Codec 字节）。不含 welcome。

```powershell
.\tools\h2t.ps1 dual prepare <Setup.exe> guestview   # 访客副本 guestView=true + view-probe；从安全房 F_Reprieve01 启动
.\tools\h2t.ps1 dual start guest       # 只启动访客；snap2 的房间与本地不同时，访客在门禁下用原版 LoadMap 跟过去
.\tools\h2t.ps1 dual start             # 权威 + 访客；dual enter <map> 让权威换房，访客自动跟随
.\tools\h2t.ps1 view synth <out|目录> --origin X,Y --door-id N [--scenario main|static|clips]
.\tools\h2t.ps1 view replay <trace>      # 假权威：监听 playerPort，收 hello 后合成 welcome，按时间戳发记录
.\tools\h2t.ps1 view status              # 门禁计数、登记表、木偶（键/id/位置/片段）、插值延迟、本席偏差、出口门
.\tools\h2t.ps1 view capture <label>     # 访客窗口截图 + 同刻状态副本
.\tools\h2t.ps1 view check <trace>       # 读回位置与轨迹（同一渲染时刻）的误差
.\tools\h2t.ps1 view anim <k> <clip> [Key=Value ...]   # 测试：对木偶带额外参数 SetAnimation（seek 试验）
.\tools\h2t.ps1 view stop
```

控制页“访客视图回放（测试工具）”面板：回放轨迹 / 状态 / 截图，调用同一后端（`GET /api/view`、`POST /api/view/action?op=replay&trace=…|op=capture&label=…`）。

回放走访客真实的 `tcp.lua` → `connection.lua` 路径；`tests/guest_trace.lua` 离线做同样的事（合成轨迹 → 帧字节 → 假 socket → `Client:poll` → `View.update`）。

## 实机得到的约束（2026-12-01）

- `SetInvulnerable` 只能对单位调用：对 `BlankObstacle` 调用时零售引擎在 `Thing::RunScriptAction` 访问冲突退出。障碍物木偶不受伤害，不需要它。
- 单位木偶的朝向用 `SetGoalAngle({ CompleteAngle = true })`；`SetAngle` 对未经 setup 的单位不生效（读回 `GetAngle` 不变）。障碍物（英雄木偶、弹体、奖励）用 `SetAngle`。
- 单位自己的片段会带根运动或转身（Brawler 的攻击前冲约 75 单位）。视图每帧比对单位 Thing 的 `GetLocation/GetAngle`，偏离权威姿态超过 0.5 就拉回（状态行 `corrections`）。
- 权威 `time` 是游戏时间，不与墙钟同速。视图用最近 20 份到达估计“权威秒/本地秒”的速率，渲染时刻 = 最少延迟的到达外推 − 2 个周期，且不超过最新快照（不外推，`starved` 计数）。
- `GetThingDataValue(Graphic)` 读到的是 Thing 的默认图形（英雄木偶为 `Blank`，Brawler 恒为 `Enemy_Brawler_Idle`），不随 `SetAnimation` 变化；当前片段只能读视图自己的记录。
- `StartFrameFraction`、`StartFrame`、`SpeedMultiplier` 传给角色 `SetAnimation` 都不报错；截图上看不出 `StartFrameFraction`/`StartFrame` 的效果（同参数多次结果不一），按“没有可用 seek”处理。
- 热更新时 `client/play.lua` 与 `client/connection.lua` 不重载（`Play` 在启动时创建），连接仍用旧的 `view.lua` 写缓冲；改了 `view.lua` 要重连（重启访客或重新回放）。

## 验收读回（D038）

`view check <trace> [view-status.txt]` 用状态文件里的渲染时刻，把每个木偶的引擎读回（`GetLocation`、`GetAngle`、`IdExists`）与轨迹在同一时刻的插值比较，并核对片段（anim 事件 + 他席英雄速度切换规则）、对象状态（门 locked/unlocked、奖励 present、可破坏物 intact/broken）和在场弹体集合。位置误差 > 1 或角度误差 > 1° 即失败。截图只作附件。
