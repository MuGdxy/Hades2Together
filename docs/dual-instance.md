# 同机双实例（测试工具）

在同一台 Windows 机器上同时运行两个 Hades II：一个权威（`serve+play`，席 1 是权威本机英雄），一个访客游戏窗口（`play`），访客经回环 TCP 加入并拿到席 2。这是开发和测试用的能力，代码全部在 `tools/dual/`，不进发行模组（`src/` 不变）。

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

## 测试专用的插件改动

`prepare` 只修改各实例 staged 插件副本，`src/` 不变：

- 访客 `client/play.lua` 末尾插入 `tools/dual/guest-probe.lua`：存在 `<profile>\Hades2Together\dual-input.txt` 命令时，`Game:ReadLocalInput` 返回命令里的移动样本，由原有 `Play:step` 发出；并记录往返计时到 `dual-probe.tsv`；
- 权威 `authority/server.lua` 末尾插入 `tools/dual/authority-probe.lua`：记录从静止起步的远端输入到达时刻和首个显示该席坐标变化的快照发出时刻到 `dual-authority.tsv`；
- 权威探针另外处理 `dual-control.txt`（`god`、`hold`、`enter`、`release`），进度写 `dual-enter-status.txt`、`dual-god-status.txt`；god 逻辑在 `tools/dual/god.lua`，复制为权威插件里的 `dual_god.lua`；
- 访客探针的 `input` 命令接受可选的第 4 个参数 `Attack1`/`Attack2`；
- 访客探针包装 `Client:sendRoomReady`，按 `dual-ready-mode.txt` 延迟或丢弃 `roomReady`（`dual ready`）；
- 两个实例都装一个 `H2T-DualProbe` 心跳插件（`tools/dual/heartbeat`），每 0.5 秒写帧数、`_worldTime` 和房间名；
- 加载器的日志控制台关闭（`Hell2Modding-Hell2Modding-General.cfg` 的 `Console Enabled = false`）。

## 往返时间的计时点

- 起点 t0：访客某一步里 `ReadLocalInput` 首次返回新的非零移动样本的时刻（同一步随即发出）；
- 终点 t1：之后第一步开始时，该步轮询到的快照里本席坐标与起步前不同；
- 分段：t0 → 权威 `Server:poll` 收到该输入（同一 `socket.gettime` 时钟）→ 权威首个显示坐标变化的快照发出 → 访客下一次轮询读到。

两端的玩家网络都是 20 Hz（每 0.05 秒一步），所以到达读到的时刻按访客步长量化，最大偏晚约 50 ms；权威应用后原版移动从静止起步，首个坐标变化可能晚一帧或一个网络步。
