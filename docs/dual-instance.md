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
.\tools\h2t.ps1 dual input 1 0 0.6   # 访客席按住向右 0.6 秒（测试用输入覆盖）
.\tools\h2t.ps1 dual rtt 120    # 访客自动做 120 次从静止起步的往返测量
.\tools\h2t.ps1 dual rtt        # 最近一次测量的中位数、p95 和分段
.\tools\h2t.ps1 dual stop       # 结束两个进程并确认退出
.\tools\dual\capture.ps1 -Label t000   # 两个游戏窗口的客户区截图（PrintWindow），附平均亮度
```

控制页（`.\tools\h2t.ps1` 后打开 `http://127.0.0.1:27779/`）的“同机双实例（测试工具）”面板提供 准备 / 启动 / 查看状态 / 停止 四个按钮，调用同一后端（`GET /api/dual`，`POST /api/dual/action?op=prepare|start|stop`）。

`prepare` 每次新建 `dual-<时间>` 目录并更新 `current.txt`，不删除旧目录。旧目录里的 `Content` 子目录是指向安装目录的 junction，手工清理时先用 `cmd /c rmdir` 删除这些 junction，不要对整个目录做递归删除。

## 测试专用的插件改动

`prepare` 只修改各实例 staged 插件副本，`src/` 不变：

- 访客 `client/play.lua` 末尾插入 `tools/dual/guest-probe.lua`：存在 `<profile>\Hades2Together\dual-input.txt` 命令时，`Game:ReadLocalInput` 返回命令里的移动样本，由原有 `Play:step` 发出；并记录往返计时到 `dual-probe.tsv`；
- 权威 `authority/server.lua` 末尾插入 `tools/dual/authority-probe.lua`：记录从静止起步的远端输入到达时刻和首个显示该席坐标变化的快照发出时刻到 `dual-authority.tsv`；
- 两个实例都装一个 `H2T-DualProbe` 心跳插件（`tools/dual/heartbeat`），每 0.5 秒写帧数、`_worldTime` 和房间名；
- 加载器的日志控制台关闭（`Hell2Modding-Hell2Modding-General.cfg` 的 `Console Enabled = false`）。

## 往返时间的计时点

- 起点 t0：访客某一步里 `ReadLocalInput` 首次返回新的非零移动样本的时刻（同一步随即发出）；
- 终点 t1：之后第一步开始时，该步轮询到的快照里本席坐标与起步前不同；
- 分段：t0 → 权威 `Server:poll` 收到该输入（同一 `socket.gettime` 时钟）→ 权威首个显示坐标变化的快照发出 → 访客下一次轮询读到。

两端的玩家网络都是 20 Hz（每 0.05 秒一步），所以到达读到的时刻按访客步长量化，最大偏晚约 50 ms；权威应用后原版移动从静止起步，首个坐标变化可能晚一帧或一个网络步。
