# 同机双实例（测试工具）

在同一台 Windows 机器上同时运行两个 Hades II：一个权威（`serve+play`，席 1 是权威本机英雄），一个访客游戏窗口（`play`），访客经回环 TCP 加入并拿到席 2。这是开发和测试用的能力，代码全部在 `tools/dual/`，不进发行模组（`src/` 不变）。

两名对等访客加专用服务器的常驻三实例见 [trio.md](trio.md)（D048/D051）：任务的实机读回今后一律用 `trio run --owner <task> ...` 接手常驻实例。

## 单实例锁

`Hades2.exe` 的 `InitWindow` 开头调用 `CreateMutexA(NULL, FALSE, "Local\sg_Hades II")`（`InitWindow+0x35`，依据 `Ship/Hades2.pdb` 符号与反汇编）。若 `GetLastError()` 为 `ERROR_ALREADY_EXISTS`（0xB7），它调用 `FindWindowA`、弹出 `MessageBoxA("Hades II Already Running")` 并 `ExitProcess(-1)`。返回的句柄不保存也不关闭，第一个进程一直持有到退出。

`tools/dual/mutex.ps1` 用 `NtQuerySystemInformation(SystemExtendedHandleInformation)` 枚举目标进程的句柄，复制到本进程后用 `NtQueryObject` 只对 `Mutant` 类型取名，找到 `\Sessions\<n>\BaseNamedObjects\sg_Hades II`，再用 `DuplicateHandle(..., DUPLICATE_CLOSE_SOURCE)` 在原进程里关闭它。不需要管理员权限，不改游戏文件。`dual start` 在每个实例创建锁后立刻关闭，所以运行中 `OpenMutex("Local\sg_Hades II")` 应失败（`lockClosed=true`）。

## 必须先运行 Steam

Steam 客户端未运行时，`Hades2.exe` 会以退出码 53 退出，并以 `steam://run/1145350//<原命令行参数>` 拉起 Steam；Steam 登录后从**安装目录**启动原版游戏（无加载器、不重定向 USERPROFILE）。这段逻辑在游戏延迟加载的 `steam_api64.dll` 里（该 DLL 含 `steam://run/%u//`、`ShellExecuteW` 与 `ExitProcess`；游戏 exe 与加载器都不含 `steam://`）。所以 `dual start` 在没有 `steam.exe` 进程时拒绝启动。`tools/stages/stage.ps1` 和 `tools/party/*.ps1` 没有这项检查，存在同样风险。

## 隔离与真实 Saved Games

每个实例有自己的 `Ship`（复制零售文件 + v0.0.2 加载器 `d3d12.dll`，SHA-256 `0DCDA102…A6FB`，取自 v0.0.2 `Hades2Together-Setup.exe` 内嵌的 payload）、`Content`（`Scripts` 复制，其余目录用 junction 指向安装目录，只读）和 `profile`（`USERPROFILE` 指向这里，插件的控制目录和 DevSaves 都在里面）。启动参数为 `/AllowSaveLoad=false /UseDevSaves=true /DevSavePathStr=<profile> /RequireFocusToUpdate=false /Windowed=true /DirectLoad=F_Reprieve01 /alternateloglocation=true`，环境变量 `SteamAppId=1145350 rom_enabled=true rom_modding_root_folder=<Ship>`。

游戏通过 Windows 的 Saved Games 已知文件夹定位设置和日志，不看 `USERPROFILE`。因此：

- 两个实例读取真实的 `GlobalSettingsWin.sjson`（只读；用 `Kill` 停止，不触发退出时的设置写回）；
- 不加 `/alternateloglocation=true` 时，`Hades II.log` 写进真实 Saved Games，第二个实例因文件被占用在画面上显示 “SaveLoad Error: Failed to create log file”（`ScreenManager::AddError` 叠加层，不是模态框，不阻塞更新）。`alternateloglocation` 是 `StartApp` 中早于日志初始化解析的布尔选项，它把日志目录（资源目录 9）从 Saved Games 改到实例自己的目录；
- 存档不写（`AllowSaveLoad=false`）。

测试前后对真实 `Saved Games\Hades II` 里的每个文件做哈希比对。

## 用法

需要：Steam 已运行、v0.0.2 的 `Hades2Together-Setup.exe`、零售版游戏（默认 `C:\Program Files (x86)\Steam\steamapps\common\Hades II`，可用 `H2T_STAGE_GAME_ROOT` 覆盖）。包目录默认在 `%USERPROFILE%\Hades2Together\dual`，可用 `H2T_DUAL_ROOT` 覆盖。

```powershell
.\tools\h2t.ps1 dual prepare C:\path\to\Hades2Together-Setup.exe   # 或设置 H2T_DUAL_SETUP
.\tools\h2t.ps1 dual start      # 启动权威，关锁，启动访客，关锁，按主显示器工作区左右平铺
.\tools\h2t.ps1 dual status     # 两个 PID、窗口标题与位置大小、房间、Lua tick 是否推进、访客席号、最近往返时间、锁状态
.\tools\h2t.ps1 dual input 1 0 0.6   # 访客席按住向右 0.6 秒（测试用输入覆盖）；第 4 个参数可加 Attack1/Attack2。guestview 包改写本席脚本（同 view input），同时驱动访客本地英雄
.\tools\h2t.ps1 dual enter F_Combat01   # 等两席都 joined 且访客在推进，再让权威经原版过门流程进入该房间
.\tools\h2t.ps1 dual god 1 on         # 席 1 原版无敌并锁 HP；all 表示全部已加入席位；off 关闭
.\tools\h2t.ps1 dual rtt 120    # 访客自动做 120 次从静止起步的往返测量
.\tools\h2t.ps1 dual rtt        # 最近一次测量的中位数、p95 和分段
.\tools\h2t.ps1 dual latency 100 20   # 访客与权威之间注入往返 100 ms、抖动 ±20 ms（默认 0 0）
.\tools\h2t.ps1 dual stop       # 结束两个进程（和延迟中转）并确认退出
.\tools\dual\capture.ps1 -Label t000   # 两个游戏窗口的客户区截图（PrintWindow），附平均亮度
```

控制页（`.\tools\h2t.ps1` 后打开 `http://127.0.0.1:27779/`）的“同机双实例（测试工具）”面板提供 准备 / 启动 / 查看状态 / 停止 四个按钮和延迟设置，调用同一后端（`GET /api/dual`，`POST /api/dual/action?op=prepare|start|stop`）。

`prepare` 每次新建 `dual-<时间>` 目录并更新 `current.txt`，不删除旧目录。旧目录里的 `Content` 子目录是指向安装目录的 junction，手工清理时先用 `cmd /c rmdir` 删除这些 junction，不要对整个目录做递归删除。

## 鼠标穿透（D044，测试工具）

用户的原则是操作只改变状态，与输入设备无关，游戏不能读用户本人的鼠标。`UseMouse=false` 已让光标位置不影响出招方向（`docs/input.md`），但鼠标点在游戏窗口上仍会经引擎按键映射变成攻击。所以 `dual start` 在把窗口放进平铺格之后，给两个游戏窗口加上：

- `WS_EX_TRANSPARENT | WS_EX_LAYERED`（0x20 | 0x80000）：系统命中测试跳过该窗口，鼠标消息落到下层窗口。分层窗口用 `SetLayeredWindowAttributes(LWA_ALPHA, 255)` 保持完全不透明；
- `WS_EX_NOACTIVATE`（0x08000000）：点击不会激活游戏窗口，它不会因为鼠标拿到前台和键盘焦点。

只改扩展样式位（`SetWindowLong(GWL_EXSTYLE)`），不发送鼠标或键盘消息，不移动光标，不改位置大小。实现在 `tools/dual/window.ps1`（`SetPassthrough`、`Get-DualMouseState`、`Set-DualMousePassthrough`）。

读回：`dual mouse`，以及 `dual status` 每个实例的 `mouse` 字段：

- `exStyle`，`transparent`、`layered`、`noActivate`，三位都在时 `passthrough=true`；
- `alpha`：分层窗口的常量透明度；
- `foreground`：是否是前台窗口；
- `hitTest`：用 `WindowFromPoint` 对客户区中心做系统命中测试的结果，`self` 或 `other:<顶层窗口类>`。`WindowFromPoint` 不向其他线程的窗口发消息。会话锁屏时 LockApp 的 `Windows.UI.Core.CoreWindow` 盖在所有窗口上，这一项就总是 `other:Windows.UI.Core.CoreWindow`，不能说明穿透。

`dual mouse passthrough on|off` 对两个正在运行的窗口开关穿透，返回前后的读回，并在 `dual-events.txt` 记一行。`dual start` 的结果里 `window.mouse` 是开启前后的读回。离线测试 `tests/dual_mouse.ps1` 在一个不激活的临时窗口上检查样式位、alpha 255、命中测试（无遮挡时）和 off 恢复原样式。

实机读回（2026-12-01，guestview 包，视频 `nomouse-20261201-214945.mp4`）：两个窗口 `exStyle` 从 `0x00000100` 变为 `0x08080120`，`alpha=255`，`foreground=false`；平铺格 `0,0` 与 `1920,0`（各 1920×1120）在开启后和运行结束时不变。安全房和 F_Combat01 里两端 `advancing=true`，`view check own` 通过（`errNow=0.00`）。PrintWindow 截图不是黑屏（平均亮度 27–76），OBS 60 s 录像 `notBlack=true`。中途 `passthrough off`、`on` 各一次，样式位按预期往返，画面不受影响。运行时会话处于锁屏，`hitTest` 一直是 LockApp。真实 Saved Games 的 13 个文件前后哈希一致。实际点击和移动鼠标留给用户人工确认。

穿透只挡窗口消息这条路径。是否还有不经窗口消息的鼠标读取路径，见 `docs/input.md`“屏蔽鼠标”的调查：零售 Hades II 的鼠标只经窗口消息进入，穿透后游戏收不到。残留情况：刚启动时游戏窗口可能仍是前台（`foreground=true`），键盘输入会进去；第一次在别处点击后前台就转走，并且不会再回到游戏窗口。

## 延迟注入（测试工具）

新准备的包里访客不直连权威：`dual start` 先在 `PlayerPort + 1`（默认 27781）启动 `tools/dual/latency.py`，访客配置的 `playerPort` 指向它，它转发到权威的 27780（trace 录制器仍直连 27780）。`dual.json` 的 `ProxyPort` 标明这一点；没有该字段的旧包照旧直连，`dual latency` 拒绝。

`dual latency <往返ms> [抖动ms]` 写包根目录的 `latency.txt`，中转每 0.2 s 重读。每个读到的数据块在 `往返/2 + u` 毫秒后写到另一端，`u` 在 ±抖动/2 内均匀分布，两个方向各自独立，所以往返落在 往返 ± 抖动 内；同一方向的数据块不早于前一块写出（保持 TCP 顺序，抖动只会让块挤在一起，不会乱序）。`latency-state.txt` 给出当前设置、连接数、每个方向自中转启动以来累计的块数、计划延迟与实测延迟（均值/最大）；`dual status` 的 `latency` 字段是它。Windows 上中转用 `perf_counter` 计时并把定时器精度设为 1 ms（`loop.time()` 只有约 15.6 ms 的步长）。控制页双实例面板有“往返延迟 / 抖动 / 设置延迟”，调用同一后端（`POST /api/dual/action?op=latency&rtt=…&jitter=…`）。

## 先进安全房，再进战斗房（D035）

`dual start` 只接受安全房包（`F_Reprieve01`，`prepare` 的默认值）；包的地图是别的房间时拒绝启动。两个进程顺序启动，访客要几十秒才加入，若权威直接进战斗房，访客进来时首席往往已经倒下。启动参数带原版选项 `/AutoAdvanceNarration=true`（与 `tools/party/host.ps1` 相同），首跑台词不会挡住输入。

`dual enter <map> [超时秒数，默认 90]`：

1. 等权威 `status.txt` 的名册里两席都是 `up`，且访客心跳帧数在增长；超时则报错；
2. 写 `enter <map>`：探针在当前房间取 `MapState.OfferedExitDoors` 中 id 最小的门，把 `door.Room` 设为 `CreateRoom(RoomData[map])`，再在原版协程里调用 `LeaveRoom(CurrentRun, door)`，即原版过门流程，只预设了门后房间。`h2t.ps1 enter`（`Game:Enter`）在已有 run 时拒绝，所以不能复用；
3. 权威快照的房间变为 `<map>` 时探针写 `loaded map=... from=... door=... requestTick=... loadedTick=... roomId=...`；失败（未知地图、30 秒内没有可用门、60 秒内未加载）写 `failed ... reason=...`。

不再临时开 god：权威的进房同步屏障（D036，`docs/view-protocol.md`）在新房的原版 `StartRoom` 激活敌人之前挂起，直到访客报告 `roomReady` 或超时。探针仍接受 `hold`/`release` 控制行，`dual enter` 不再写它们。返回值带 `roomSync`（权威状态行的字段）。

`dual ready normal|drop|delay <秒>`（测试开关）：写访客的 `dual-ready-mode.txt`，访客探针包装 `Client:sendRoomReady`，`delay` 让每个 `roomReady` 在应发后再晚这么多秒，`drop` 不发（走权威超时路径）。访客记录写 `dual-ready.tsv`（`due/sent/dropped <inst> <时刻> <模式>`，以及本席对齐 `aligned <inst> <时刻> <tick>`，20 Hz 精度）和 `dual-ready-state.txt`；`dual status` 的 `guestRoomReady` 是后者的字段，`guestReadyMode` 是当前开关。

`dual status` 的 `authority` 字段给出名册、最近一次 enter 结果和每席 god 状态与 HP（`seat1=on:30 seat2=off:23`，`-` 表示该席当前没有单位）。

`dual door <map>`（D039 测试准备）：探针把当前房间每扇已提供出口门的门后房间设为 `CreateRoom(RoomData[map])`（与 `enter` 的准备相同），写 `dual-door-status.txt`（`door map=... doors=<id,...> tick=...`）。dual 的 run 是从 `F_Reprieve01` 直接进的 `F_Combat01`，原版为门生成的门后房间（实测 `F_Opening01`）在 `ChooseEncounter` 里没有可用遭遇（`RunLogic.lua:1079` 报错），所以走原版过门之前先用它把门后房间设成能加载的房间。

`dual god <seat|all> on|off`：探针对该席原版单位调用 `SetUnitInvulnerable(unit, "H2TDualGod", { Silent = true })`，并在每个权威步把 `Health` 抬回开启时的值；该席换了单位（换房）时标志跟到新单位上。off 调用 `SetUnitVulnerable(unit, "H2TDualGod")`，其他来源的无敌标志不受影响。录制要拿真实的受击和伤害事件，所以录制流程里不对全部席位开 god，只在需要时对个别席位开（见 `docs/view-protocol.md`）。

推荐的录制流程：`dual start` → `trace record <秒> <文件>`（录制器等端口就绪后才开始）→ `dual enter F_Combat01`。

## 快速循环：热加载、重置与检查点（不重启游戏）

每轮验证不必 `dual stop` + `dual start`（约 30–60 s，还要重新加入、重新进房）。同一对进程上：

```powershell
.\tools\h2t.ps1 dual reload                  # 本检出的 src/ 与探针同步进包，两端热加载；读回代号、提交、包装
.\tools\h2t.ps1 dual reset                   # = dual reset safe：两端回到“刚 dual start 完”的等价状态
.\tools\h2t.ps1 dual checkpoint save cleared # 记下当前房间的进房检查点（清场后存则阶段为 cleared）
.\tools\h2t.ps1 dual reset cleared           # 回到该检查点（cleared：原版 Kill 逐波清场到奖励出现）
.\tools\h2t.ps1 dual checkpoint list
.\tools\h2t.ps1 dual fingerprint             # 读回指纹（权威 + 访客）
.\tools\h2t.ps1 dual fingerprint save fresh  # 存一份；compare fresh 比较，compare <名> combat 允许每场战斗的计数不同
```

### dual reload

1. `tools/dual/plugin.ps1` 生成两个实例的插件文件（`src/`、实例 `config.lua`、插入探针后的 `authority/server.lua` / `client/play.lua`、权威的 `dual_god.lua` `dual_hits.lua` `dual_reset.lua`），与 `prepare` 用同一函数；只写内容变化的文件，最后写 `dual_build.lua`（`commit` = 本检出 HEAD，`src/`、`tools/dual/` 有未提交改动时带 `+dirty`；`synced` = 时间），所以每次至少有一个文件变化。
2. 加载器按文件修改时间重跑 `main.lua` → `src/reload.lua`。热加载在新环境重新导入运行模块；除了原有的 Game/Menu 元表替换，现在还把存活的 `playerServer`（权威）、`playerClient` 和它的 `client`（访客）的元表换成新导入的 `authority/server.lua`、`client/play.lua`、`client/connection.lua` 类表。套接字、席号、连接代数、视图缓冲都在对象里，不动；所以改服务端、客户端或探针代码不需要重启。
3. 读回：权威 `dual-fingerprint.txt` 与访客 `dual-probe-state.txt` 的 `reload=`（热加载代号，首装为 0）、`reloadAt=`、`rebound=`（换了类的对象）、`build=`、`probe=`（探针版本号）；包装检查：权威 `worldView=<在顶层的包装>/<包装数>`、`hitsTop=true`（命中探针的 `DamageEnemy` 包装在顶层）、`seatScope=true`；访客 `gateTop=<在顶层>/<门禁包装数>`。日志 `LogOutput.log` 写 `Lua reloaded generation=N rebound=...`，失败写 `Lua load failed`（`dual reload` 返回 `state=failed`）。
4. 探针状态挂在服务端对象上（`server.dual`、`server.dualHits`），包装用 `state.module` 调最新副本，所以重复热加载不重复包装、不丢 god / 检查点。

做不到热加载、必须重启的情况：改 `main.lua`、`reload.lua`、`config.lua`、`def.lua`（入口与配置只在首装读取）；改原生代码、加载器或 `H2TGuest.bin`；改 `dual prepare` 的包参数（地图、guestview、端口）或心跳插件；游戏崩溃或卡死；Lua 已改坏了存活状态的数据结构。`reload.lua` 本身的改动要先 `prepare` + `start` 一次才生效。

### dual reset safe（原版依据）

权威：`tools/dual/reset.lua`（复制为 `dual_reset.lua`）在原版 `LoadMap(F_Reprieve01)` 的 `OnPreThingCreation` 第一句 `RandomInit()`（`RoomLogic.lua:136`）里把 `GameState`、`CurrentRun` 置空、`NextSeeds[1]` 清掉。随后原版处理器发现 `GameState == nil`，走 `StartNewGame(map)` → `StartNewRun`（`RunLogic.lua:312`），然后 `OnAnyLoad` → `StartRoom`，与 `/DirectLoad=F_Reprieve01` 启动走的是同一条路径。进房仍经 D036 屏障，访客按原有 `Gate.follow` 跟进安全房。

一并清掉（测试探针做，不加 src 入口）：god（全部关闭）、进行中的 `dual enter`、命中探针计数（`Hits.clear`）、`Game.killAllRequest`、`Game.roomSync`（下次进房新建）、`Game.exitVote`（D039，`Game:ExitVoteState` 下次新建 `ExitVote.new()`）。按新 run 自然清零的：主英雄 HP 与祝福（新 `CurrentRun.Hero`），访客席 HP 与祝福（都在该席随 run 保存的英雄表上，`SeatContext.seatHero` 按 run 表身份索引，D047 P2），`world_view` 实体键（按房间实例重置）。访客：本席脚本停止（写只有 id 的 `own-input.txt`），探针 `reset` 命令清零视图计数（`received`、`played`、事件、偏差、呈现计数）和本席统计（`Own.resetStats`）；木偶与缓冲在换房时已按原逻辑重建。门禁计数不改（它们是 D040 的证据），`dual fingerprint` 给出相对 reset 结束时基线的增量 `sinceReset`。

### 检查点（D035 前态）

原版只在 `LeaveRoom` 末尾 `RequestSave({ StartNextMap = 下一房 })`（`RoomLogic.lua:4403`，此时已选定下一房、遭遇、`RandomSetNextInitSeed`）和 `UnlockRoomExits` 时存档；读档时 `OnAnyLoad` 要么 `StartRoom`（重打遭遇），要么 `RestoreUnlockRoomExits`（直接开门）。“清场后、奖励未拾取”不是原版可恢复的状态。所以：

- 权威探针包装 `RequestSave`，每次带 `StartNextMap` 的调用都留一份 `CurrentRun`、`GameState`（保持共享引用与环的深拷贝）、`NextSeeds[1]`、各访客席的英雄表（祝福、HP、魔力，D047 P2）——即原版检查点的内容加上访客席的英雄；
- `dual checkpoint save <名>` 把“当前房间的进房检查点”存为该名；当前房间遭遇已完成则阶段为 `cleared`，否则 `start`；出口已解锁时拒绝；
- `dual reset <名>`：在 `RandomInit` 换入检查点的副本（每次重新复制，检查点本身不变）后跑原版 `LoadMap` → `StartRoom`；`cleared` 阶段再每 0.5 s 调一次 `Game:KillAll`（原版 `Kill`）直到遭遇完成、奖励出现在房间里且出口仍锁着，然后报告就绪。

界线：用原版 `Kill` 清场只是“准备前态”。被测动作本身是战斗（伤害、受击、敌人行为、击杀奖励的掉落过程）时，仍须真实战斗（`bots`），不能从 `cleared` 检查点开始。检查点只在内存里，进程退出即丢失。

### 指纹与允许的差异

权威 `fp`：`room`、`seats`、`seat<n>=HP/最大HP/祝福数`、`enemies`、`requiredKill`、`doors`、`exitsUnlocked`、`encounter`、`encounterDone`、`rewards`、`depth`、`history`、`money`、`sync`、`hits`/`hurts`/`hitErrors`、`worldView`/`hitsTop`/`seatScope`、`exitVote`、`god`。访客：连接与席号、`localRoom`、视图房间与对齐、木偶数、`gateInstalled`、`gateHashEqual`、`viewLocalForeign`/`Subset`、`viewSendRefused`、门禁计数与 `sinceReset` 增量、`gateTop`。

`dual fingerprint compare` 允许的差异：代码相关（`reload*`、`rebound`、`build`、`synced`、`probe`）；只增不减的实例号（`roomId`、`viewInst`、`alignedInst`）；进程内累计（`mapLoads`、`syncHolds`、`resets`、`viewReceived`、`ownSamples`、门禁累计 `counters`）。`combat` 另外允许 `hits`、`hurts`。`enemies`/`enemyNames` 只有在两边都只有 F_Reprieve01 的环境单位 `ShadeMerc` 时才允许不同：它们的数量在每次 `StartRoom` 随机（实测 3–8，首次启动也一样随机）。访客 `gateHashEqual` 允许不同，`gateHashOther` 严格比较：门禁审计的变化路径只有 `CurrentRun/GameState.WeaponsFiredRecord`（访客本席开火时原版 `OnWeaponFired` 处理器计数，审计本身标为 `role=diagnostic`），与 reset 无关。

### 不能用 Lua 恢复的引擎侧状态

- 引擎对象 id 计数只增（新房间的对象 id、`roomId`、视图实例号与 reset 前不同）；测试按名字和席位比较，不按 id。
- `SessionState`（`MapLoads` 等会话计数）、已登记的原版触发器（`OnWeaponFired`、`OnProjectileCreation` 等由 `world_view` 首次登记，无法注销；它们经 `s.module` 调最新模块，不重复登记）和 H2T 的 `rom.on_import` / `OnAnyLoad` 回调都留在进程里。
- 引擎侧已加载的资源包、语音库、音频状态只增不减（不影响逻辑，会影响加载耗时）。
- 访客的 `GameState` 不重建（门禁保证它不被写，`gateHash` 基线保持首次的值）。
- `safe` 用时钟种子，与首次启动一样每次不同；检查点用存下的 `NextSeeds[1]`，但引擎侧其它随机流（物理、动画）不受控，同一检查点两次的敌人生成位置可能不同。
- 检查点恢复后访客席的英雄表（祝福、HP、魔力）随检查点恢复（副本，按同一名册席位索引）。

### 推荐工作流

```powershell
# 一次：准备并启动（改了 reload.lua / main.lua / 原生 / 包参数时才需要再来一次）
.\tools\h2t.ps1 dual prepare <Setup.exe> guestview
.\tools\h2t.ps1 dual start
.\tools\h2t.ps1 dual fingerprint save fresh
# 每次改完 Lua：
.\tools\h2t.ps1 dual reload        # state=reloaded，两端 reload 代号 +1，build 是本次提交
.\tools\h2t.ps1 dual reset         # 回到起点；dual fingerprint compare fresh 应 equal=true
.\tools\h2t.ps1 dual god all on    # reset 会关掉 god
.\tools\h2t.ps1 dual enter F_Combat01
.\tools\h2t.ps1 bots start --seats 1,2   # 被测动作是战斗时必须真打
# 读回（dual fingerprint / bots status / reward list ...）
# 只测清场后的动作（拾取、出门）时：清场一次后 checkpoint save cleared，之后每轮 dual reset cleared
```

真的要重启：游戏崩溃或卡死；`dual reload` 返回 `failed`/`timeout` 且修正后仍不恢复；改了上面“做不到热加载”列出的文件；`dual reset` 失败（`dual-reset-status.txt` 为 `failed`）且原因不是测试代码本身。

## 测试专用的插件改动

`prepare` 只修改各实例 staged 插件副本，`src/` 不变：

- 访客 `client/play.lua` 末尾插入 `tools/dual/guest-probe.lua`：存在 `<profile>\Hades2Together\dual-input.txt` 命令时，`Game:ReadLocalInput` 返回命令里的移动样本，由原有 `Play:step` 发出；并记录往返计时到 `dual-probe.tsv`；
- 权威 `authority/server.lua` 末尾插入 `tools/dual/authority-probe.lua`：记录从静止起步的远端输入到达时刻和首个显示该席坐标变化的快照发出时刻到 `dual-authority.tsv`；
- 权威探针另外处理 `dual-control.txt`（`god`、`hold`、`enter`、`release`），进度写 `dual-enter-status.txt`、`dual-god-status.txt`；god 逻辑在 `tools/dual/god.lua`，复制为权威插件里的 `dual_god.lua`；
- 权威探针还处理 `reset <safe|名> <id>`、`checkpoint save <名> <id>`（`tools/dual/reset.lua` → `dual_reset.lua`），写 `dual-reset-status.txt`、`dual-checkpoint-status.txt`，每 0.5 s 写 `dual-fingerprint.txt`；两端探针都读 `dual_build.lua`（提交哈希）和 `H2TReload`（热加载代号）；
- 访客探针的 `input` 命令接受可选的第 4 个参数 `Attack1`/`Attack2`；
- 访客探针包装 `Client:sendRoomReady`，按 `dual-ready-mode.txt` 延迟或丢弃 `roomReady`（`dual ready`）；
- 两个实例都装一个 `H2T-DualProbe` 心跳插件（`tools/dual/heartbeat`），每 0.5 秒写帧数、`_worldTime` 和房间名；
- 加载器的日志控制台关闭（`Hell2Modding-Hell2Modding-General.cfg` 的 `Console Enabled = false`）。

## 往返时间的计时点

- 起点 t0：访客某一步里 `ReadLocalInput` 首次返回新的非零移动样本的时刻（同一步随即发出）；
- 终点 t1：之后第一步开始时，该步轮询到的快照里本席坐标与起步前不同；
- 分段：t0 → 权威 `Server:poll` 收到该输入（同一 `socket.gettime` 时钟）→ 权威首个显示坐标变化的快照发出 → 访客下一次轮询读到。

两端的玩家网络都是 20 Hz（每 0.05 秒一步），所以到达读到的时刻按访客步长量化，最大偏晚约 50 ms；权威应用后原版移动从静止起步，首个坐标变化可能晚一帧或一个网络步。
