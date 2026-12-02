# 常驻三实例：专用服务器 + 两名对等访客（测试工具）

`tools/trio`（`h2t.ps1 trio ...`）在本机常开三个 Hades II，作为所有任务共用的实机测试环境（D048、D051、D052）：

| 实例 | 角色 | 席位 | 端口 |
| --- | --- | --- | --- |
| `server` | `serve`，本机不坐人 | — | 监听 TCP 27780 |
| `guest1` | `play`（访客视图），名 `Guest1` | 席 1 | 经延迟中转 27781 |
| `guest2` | `play`（访客视图），名 `Guest2` | 席 2 | 经延迟中转 27782 |

两名访客都只经网络提交输入，都走本席预测、门禁和访客视图（D040），地位对等。席号按加入顺序分配（`Session.join`），所以启动时先等 `guest1` 拿到席 1 再启动 `guest2`；席位按名字保留，单个访客重启后取回原席。

为什么是新目录而不是扩展 `tools/dual`：dual 的每个命令都写死了 `authority`/`guest` 两个实例和“席 1 = 权威本机”，而 trio 是常驻、多任务共享、带锁和网页的另一种生命周期。trio 复用 dual 中按实例名参数化的部分（启动、互斥锁处理、窗口、插件暂存、重载/重置的读回函数），`tools/dual/plugin.ps1` 多了 `server`/`guest1`/`guest2` 三个角色，`prepare.ps1` 多了 `-Topology trio`。dual 的行为不变。

服务器不坐人（D049）：原版玩家单位属于第一个入席的席位（通常是席 1，`docs/seat-context.md` §10.1，只是绑定事实）；每个席位窗口的镜头框住所有在线存活席（D047 P5，`docs/seat-context.md` §13.5，`trio camera` 读回两个访客窗口）；服务器窗口不做镜头（D078）。

## 目录

固定包目录 `%USERPROFILE%\Hades2Together\trio-shared`（`H2T_TRIO_ROOT` 可改）：

- `package\`：三个实例（`server`、`guest1`、`guest2`，各有 `Ship`、`Content`、`profile`），`trio.json`，`dual-events.txt`（启动、重载、重置事件），`latency-guest<N>.txt`。
- `lock.json`：当前锁（含 `expectSeconds`、`deadline`、`holderChat`、`command`、`extensions`）；`lock-events.txt`：取锁、延长、提醒、释放、回收陈旧锁的记录；`last-holder.json`：上次持锁者；`lock-remind.json`：当前锁已发的提醒（次数、时间）；`watch.pid`、`watch\`：锁提醒进程及其脚本快照。
- `build.json`：最近一次 reload 的分支、提交、检出目录、时间与持锁者。
- `web\tools\`：控制页运行用的 `tools/` 快照；`web.pid`。
- `bots\`：`trio bots` 的状态与时间线。

沿用 dual 的做法：每实例独立 `USERPROFILE`，`/alternateloglocation=true /AllowSaveLoad=false /UseDevSaves=true`，启动后立刻关闭多实例互斥锁，启动前检查 Steam 在运行，不允许包外的 Hades II 同时运行（例如某个 dual 包）。

## 多套 trio 与资源守卫（D082，`tools/trio/pool.ps1`）

用户决定：可以多开常驻三实例（服务器 + 2 访客为一套），在资源到 60% 之前尽量多开。

| 套 | store | 端口（服务器/中转 1/中转 2） | OBS |
| --- | --- | --- | --- |
| 1（主套，常驻，不回收） | `trio-shared`（`H2T_TRIO_POOL` 可改） | 27780/27781/27782 | websocket 4455，集合/配置/场景 `H2T`，`media\record-state.json` |
| N（额外套，N ≤ 4，`H2T_TRIO_POOL_MAX`） | `trio-shared-N` | 27780+10(N−1) 起 | 自己的 OBS 进程（`--multi --websocket_port 4455+N−1`），`H2T-N`，`record-state-N.json` |

每套有自己的包、锁（`lock.json`）、锁提醒进程、`dual-events.txt`、`build.json`、`config.json` 与语言文件；锁互不干扰。控制页只有一个（主套带起，27779），首屏列出每套的状态、端口、持有者、build 和资源守卫，其余面板是主套。

**分配**：

- `trio run` / `trio reload --owner` 不带 `--trio`、也没有 `H2T_TRIO_ROOT` 时由池分配：先取第一套**空闲且在运行**的（主套优先；主套停了也算，取锁后的健康检查会重启它）；都占用时，若有停着的额外套或还能新建一套（已知 Setup.exe：`trio pool add --setup <exe>` 记进 `pool.json`，或 `H2T_DUAL_SETUP`）且资源守卫允许，就取它（新套先 `prepare`，健康检查启动它）；否则 `--wait` 时等任一套空闲（stderr 报 `waiting ... for any trio set: trio is held by ...; trio 2 ...`），不等则立即失败并列出各套持有者与守卫拒绝原因。
- `--trio N` 指定一套（停着的或新的额外套同样要过守卫）。
- `trio run` 把选中套的 store 放进命令的 `H2T_TRIO_ROOT`，所以 `--cmd` 里的 `h2t.ps1 trio ...` 和读 `H2T_TRIO_ROOT` 的现有 live 脚本不改就在那一套上运行。读回 `trio`（套号）、`placed`（怎么选的）、`store`。
- 多步持有（`trio reload --owner`）被放到额外套时，同一个 shell 之后的 `trio ...` 命令按“哪一套的锁由本 shell 持有”找到它；也可以设 `H2T_TRIO_ROOT = <读回的 store>`。
- `H2T_TRIO_ROOT` 已设置（在 `trio run` 内、或测试自己的 store）时不分配，行为与单套时完全相同。只有主套时，所有命令的行为与之前相同。

**资源守卫**（启动一套额外套前）：容量 = 总量 − 非本项目进程的占用（系统、Docker、Slack 等不计入本项目）；本项目 = 池里各套的 Hades II（按可执行路径在套目录下）、OBS、我们的中转/网页/锁提醒进程（按 pid 文件）。四项：

| 项 | 总量 | 本项目占用 |
| --- | --- | --- |
| `resident` 驻留内存 | 物理内存；已用 = 总量 − Available MBytes | 工作集 |
| `commit` 提交 | Commit Limit；已用 = Committed Bytes | 私有字节（Private Bytes） |
| `gpu` 显存 | `nvidia-smi` memory.total/used | 每进程 `\GPU Process Memory(*)\Dedicated Usage` |
| `cpu` | 100% | 进程 CPU% ÷ 逻辑核数 |

预测 = 本项目占用 + 一套的增量。一套的增量每项取三者最大：下限（本机测到的最大稳定套：驻留 5.6 GB、提交 21.2 GB、显存 14.6 GB、CPU 6.5%）、历史上测到的最大整套值（`pool-cost.json`，每次采样更新）、当前运行中整套的平均。**活动套**（有任一游戏进程，或锁被持有、正在启动）至少按一整套计，读回 `activeSets`/`paddedSets`：启动或重启中的套还没加载完，不能拉低预测（第一版就因此在主套重启时放行了第 3 套，2026-12-02）。任一项预测超过容量的 60% 就拒绝，读回每项 `total/otherUse/capacity/project/perSet/predicted/projectPercent/predictedPercent/ok` 和一句原因，例如 `gpu: predicted 29184MB of capacity 30459MB = 95.8% > 60% (other processes 2148MB, project now 14650MB, one set 14534MB)`；拒绝记进主套的 `pool-events.txt`。

**回收**：主套的锁提醒进程每 30 s 采样一次（`pool-samples.json`，保留 10 分钟）；某项本项目占用在最近 60 s 的每个样本（至少 3 个、跨度 ≥ 40 s）都超过 60% 时，取锁后停掉编号最大的空闲额外套（占用中的套和主套不动），记进 `pool-events.txt` 与该套 `lock-events.txt`。持续超限时也不再新开（守卫的预测必然超限）。

命令：

```powershell
.\tools\h2t.ps1 trio pool status               # 每套：状态、pid、端口、锁、build；资源四项与“再开一套”的判定；持续超限项
.\tools\h2t.ps1 trio pool guard                # 只读：现在再开一套的判定与数值
.\tools\h2t.ps1 trio pool add [--setup <exe>]  # 过守卫后准备并启动下一套额外套（拒绝时读回原因，不启动）
.\tools\h2t.ps1 trio pool start <n> | stop <n> # 额外套；stop 先取该套锁（占用中则拒绝）
.\tools\h2t.ps1 trio pool reap                 # 采样一次并按上面的规则回收
.\tools\h2t.ps1 trio run --owner x --expect 10m --trio 2 --cmd "..."
```

同时启动两套会在原版单实例互斥量上竞争（新进程在别的实例关闭 `sg_Hades II` 之前看到它就退出）：`Start-Trio` 用命名互斥量 `Local\H2T-TrioStart` 串行。别的套的 Hades 不算“包外的 Hades II”。额外套的窗口与主套用同一平铺位置（叠在一起；录像用 Windows Graphics Capture，被遮挡也能录）。

窗口标题：每个实例由本套启动时（`Start-DualInstance -Title`，平铺时补上）把**自己的**窗口改成唯一标题 `Hades II [<套号>-<实例>]`（如 `Hades II [1-guest2]`）；所有按标题找游戏窗口的地方都接受 `Hades II`、`Hades II [..]`（`Test-DualGameTitle`）。录像：`trio record start/stop` 在第 N 套上用第 N 个 OBS 进程，OBS 按本套窗口的唯一标题绑定，只碰本套窗口（按 pid 找到本套窗口，标题不是唯一标题时只改它自己）；从不改别的套的窗口。第一版曾在绑定时临时改名所有其他 Hades 窗口（`Hades II H2T-hold`），被杀掉的实例让恢复中断、留下残留标题，挡住了 perseat/shotiso/p5use/dialog 的录像，已删除。全局 `user.ini` 等由第一个启动的 OBS 备份，由最后一个退出的 `record stop` 恢复（`obs-global-pending.json` 交接）。

离线测试 `tests/trio_pool.ps1`；实机 `tools/trio/live-pool.ps1`（在 `trio run --trio 1` 内）。

### 实机读回（2026-12-02，`d8dbe6a`，视频“多套 trio：资源守卫拒绝第二套”）

本机实测每套（3 个 Hades II + 中转/网页/提醒）：驻留约 5.1 GB、提交约 19.3 GB、显存约 13.0 GB（每个 Hades 专用显存约 4.3 GB）、CPU 约 6.5%。非本项目占用：内存约 33 GB、提交约 52 GB、显存约 2.2 GB。

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| 资源 | 主套由本任务持有 | `trio pool status` | 1 套 running；再开一套：驻留 35.3%、提交 88.5%、显存 85.6%、CPU 20.5% → 拒绝 |
| 守卫拒绝 | 3 个 Hades 在跑，第 2 套未准备 | `trio pool add --setup <exe>` | `started=false`，`commit: predicted 39911MB of capacity 44801MB = 89.1% > 60%`、`gpu: predicted 26047MB of capacity 30426MB = 85.6% > 60%`；之后仍 3 个 Hades，第 2 套未准备 |
| 第二个 owner | 主套被持有 | `trio run --owner multitrio-b`（不带 `--trio`） | 立即失败：`trio is held by multitrio (...); resource guard refuses one more trio set ...`（同上数值） |

所以在原生设置、60% 规则下本机只能常驻一套，瓶颈是显存与提交。第二段（下节）降低每实例占用后可常驻两套。

### 实例渲染设置（第二段，`trio config render`）

原版引擎配置字段可作启动参数 `/<字段>=<值>`（`OptionSet.cpp` 记 `argument: ...`，与 `/Windowed=true` 同一机制；字段名见 `Hades2.exe` 配置表，用户档案里同名字段在 `GlobalSettingsWin.sjson`，D040 不动它）。逐项实测（`tools/trio/measure.ps1`：trio-shared-2 的一个 server 实例，进 F_Reprieve01 稳定后采样 GPU Dedicated、Private Bytes、工作集）：

| 设置 | 视口 | 包 | 显存 | 提交 | 驻留 |
| --- | --- | --- | --- | --- | --- |
| 原生（无参数） | 3840x2160 | 1080p（加载 2562 MB） | 4322 MB | 6330 MB | 1600 MB |
| `/X=1280 /Y=720 /WindowX=1280 /WindowY=720` | 1280x720 | 720p | 1497 | 3559 | 1635 |
| `/X=960 /Y=540 /WindowX=960 /WindowY=540` | 960x540 | 720p（1181 MB） | 1419 | 3494 | 1567 |
| `/X=640 /Y=360 ...` | 640x360 | 720p | 1325 | 3397 | 1608 |
| `/AutoDetectLowResAssets=false /UseLowResAssets=true` | 3840x2160 | 720p | 2946 | 4952 | 1605 |
| `/GraphicsQualityPreset=GraphicsQualityPreset_Low`、`/UseLowResAssets=true`（单独）、`/FpsLimit=30`、`/Resolution=1280x720` | 不变 | 不变 | ≈4300 | ≈6300 | — |

低分辨率时引擎自己改用 720p 包（日志 `Using 720p packages because IsLowResolution() is true 960x540`），这是显存与提交的大头。画质预设被 `AutoDetectDetailPreset` 覆盖（日志仍 `Set GraphicsQualityPreset: GraphicsQualityPreset_High`）；它在原版脚本里只用于 `CombatPresentation.lua:2330` 的镜头缩放夹紧（表现层）。帧率上限不影响内存。

选定：服务器与访客都用 960x540（与录像格子同大），池内各套一致，`<池根>\render.json`：`trio config render [server|guest|all <WxH|native>]`。启动时作为 `/X /Y /WindowX /WindowY` 传给每个实例并记进 `<实例>\launch.txt`；设置改了以后，该套下次取锁的健康检查报 `render settings changed` 并按新设置重启。守卫的每套下限按渲染设置取（960x540：驻留 5.6 GB、提交 11.3 GB、显存 4.4 GB；未测过的设置用原生下限），`pool-cost.json` 的历史最大也按渲染设置分开记。

逻辑不受影响的读回（2026-12-02，`3b95caa`，视频“实例降耗对照”两段）：主套在原生与 960x540 下各跑一遍 `tools/seatctx/p7-live.ps1`，9 项结果相同（N1–N3、A1/A2/R1/R2、C、C release：相同的席位被封、相同的席位移动，位移量在正常范围内波动），钩子表与不变量（leak/foreignWrite/caught/error 0）相同。960x540 下主套三实例合计显存 4.3 GB、提交 10.9 GB（原生约 13 GB、19–21 GB）。

### 两套同时（2026-12-02，`87b47e2`，视频“两个 owner 同时实机”两段）

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| 守卫 | 960x540，只有主套 | `trio pool status` | 再开一套：提交 47.7%、显存 28.6% → 允许 |
| 放到第 2 套 | 主套由 multitrio-a 持有 | `trio run --owner multitrio-b`（不带 `--trio`） | `placed = new set 2 (start; guard allowed)`，第 2 套启动（端口 27790），7 项读回 ok |
| 同时录像 | 两套都在运行 | 两个 owner 同时 `trio run --trio 1` / `--trio 2`，跑 `tools/trio/live-twosets.ps1`（会合点：等对方录像开始） | 两段录像 11:40:28/11:40:29 开始，各约 26 s，两个 OBS 进程（4455/H2T、4456/H2T-2），绑定的窗口为 `Hades II [1-*]` 与 `Hades II [2-*]`；两边进房屏障放行、两访客跟随、原版清场、隔离计数 0；用户 OBS 文件未变 |
| 两套常驻 | 两套都在运行 | `trio pool status` | 本项目：提交 48.2%、显存 28.6%、驻留 34.8%、CPU 18.3%，都在 60% 以内；再开第 3 套的预测是提交 72%，被拒绝 |

## 接手与释放（所有实现者的实机读回都这样做）

三实例常开，不要 `stop`。锁只绑在热更新上（D051）：

```powershell
# 推荐：一次作业包住全部读回。取锁 → reload 本检出的 src → reset safe → 命令 → reset safe → 释放
.\tools\h2t.ps1 trio run --owner p1 --expect 10m --wait 600 --cmd ".\tools\h2t.ps1 trio enter F_Combat01; .\tools\h2t.ps1 trio bots start --seconds 60"
```

- `--expect <时长>`（必填，`20s`、`15m`、`1h30m`，10 秒到 12 小时）：预估持锁多久，锁记录 `deadline = 取锁时刻 + expect`。缺少时拒绝并给出用法。按整段命令（含 reload、两次 reset）的实际耗时估，宁可略宽。

- `--cmd` 是一条 PowerShell 命令行（`;` 串多条，或 `& .\my-check.ps1`），在持锁的 `trio run` 进程下运行；`trio run` 以它的退出码结束。
- `--wait <秒>`：锁被占用时等待；默认 0，立即失败并报出持锁者。
- `--reset <checkpoint>`：接手后的重置目标（默认 `safe`）。结束时总是 `reset safe`。
- 取锁后先做健康检查（`trio run`、`trio reload --owner` 都做）：三实例在跑且心跳不超过 20 s（原版脚本报错对话框会让进程活着但游戏线程停住）、两名访客都在自己的席位。不健康就自动 `stop` + `start`，再 `reset safe`；一次 reset 失败（超时、游戏停住，例如上一轮留下的半截 `reset new`）同样重启后再试一次。读回 `recovered`：`["start: server heartbeat 95 s old (game thread stopped)", "end: reset safe failed: ..."]`（`start`/`end` 是 `trio run` 开始/结束时，`take` 是 `reload --owner` 取锁时）。
- `trio run` 结束时（命令成功、失败、抛错都一样）再查一次健康，不健康就重启，然后 `reset safe`（失败也重启再试一次），读回 `released = reset safe`；仍失败时读回 `releaseError`，锁照样释放。离线测试 `tests/trio_health.ps1`（替身游戏：`fake-health.txt`、`fake-reset-fail.txt`）。
- 录像跟着持锁走（lead，multitrio）：`trio record start` 把该套当前锁的令牌写进录像状态（`media\record-state.json`，第 N 套 `record-state-N.json`）。`trio run` 结束时（成功、失败、抛错一样）停掉令牌属于本次 run 的录像，读回 `recordStopped`；每次取锁（`trio run` 开始、`reload --owner`）若该套“录像中”但令牌不是新持有者的，判为陈旧并停止（保留文件），读回 `recovered`：`start: record-stale: label=... since=... token=... stopped file=...`。离线测试 `tests/trio_health.ps1` 第 8 段。
- 命令失败、抛错时照样 `reset safe` 并释放。`trio run` 被杀时锁留下，但持有进程已不在，下一个取锁者把它当陈旧锁回收并写进 `lock-events.txt`。

不方便包成一条命令时（分多步交互）：

```powershell
.\tools\h2t.ps1 trio reload --owner p1 --expect 20m   # 取锁（持有者 = 调用它的 shell）并热更新本检出的 src
.\tools\h2t.ps1 trio reset                       # 其余子命令不检查锁
...                                              # 读回
.\tools\h2t.ps1 trio reset safe
.\tools\h2t.ps1 trio release --owner p1          # 释放；调用 shell 结束后锁也视为陈旧
```

`status` 和控制页显示当前持锁者、分支/提交、开始时间、已持有秒数，以及 `build.json`，便于看清现在跑的是谁的代码。

### 换分支布局（插件同步是镜像）

热更新跨越常驻状态格式（`STATE_SCHEMA`，[模块](modules.md#常驻状态格式热更新边界)）时运行中的实例拒绝装入，`reload`/`run` 随即重启三实例（约 50 s），不会留下读不懂活对象的进程。

**同步对加载器是原子的**（scale：主套三次 `reload failed`，加载器读到半同步的包，如 `hack/game.lua:57 cannot open hack/seat_world.lua`）：加载器只要有一个文件变了就重跑 `main.lua`。现在同步先写插件目录里的 `sync.hold`（内容是 os.time），这期间每次重跑 `main.lua` 都只记 `Lua reload deferred: plugin sync in progress` 并直接返回（不加载）；所有文件就位后删掉 hold，最后再写 `dual_build.lua`，由这一次改动触发唯一一次完整加载。进程的首次加载从不等待；超过 2 分钟的 hold（同步中途死掉留下的）被忽略。`trio reload` 每个实例的日志偏移取在 hold 删除的那一刻，成败只按同步完成后的那一代判定。离线测试 `tests/dual_sync.ps1`（在每一步文件操作后模拟加载器：有 hold 时延后，否则必须读到完整的新包；不理会 hold 的加载器在一次换布局中会读到 9 个半同步状态）和 `tests/reload.lua`（`main.lua` 的延后、过期 hold、首次加载）。

`reload`、`run` 和 `prepare` 用 `tools/dual/plugin.ps1` 的 `Write-DualPluginFiles` 同步插件：先删掉包清单里没有的 `.lua` 文件和因此变空的目录（例如别的分支留下的 `test/init.lua`、`ready.lua`），再写入有变化的文件；非 Lua 文件（安装带的 `manifest.json`）保留。同步改到了协调器 `src/reload.lua`（`main.lua` 缓存它，热更新换不掉）时，`trio reload`/`run` 自动把三实例停掉再按新文件启动，返回 `state = restarted`（`run` 视同成功）；`dual reload` 返回 `restart-required`，需 `dual stop` + `dual start`。离线测试 `tests/dual_fastloop.ps1` 来回切换两种布局。

### 真实 Saved Games 守卫（D040，shotiso）

游戏按 Windows 已知文件夹 Saved Games 定位档案根目录（不看实例的 `USERPROFILE`），截图写在 `<Saved Games>\Hades II\Screenshots`。2026-12-02 的 10 张误写截图全部来自 trio 实例（服务器与两访客）的原版脚本报错：`resume` 里的 `assert`（`Main.lua:169`）→ 引擎断言（`Program.cpp:966`）→ `App::ReportBug` → `App::RequestScreenshot` → `App::CheckBugReport` 记 “CheckBugReporter: screenshot was requested. Screenshot marked ready: C:\Users\…\Saved Games\Hades II\Screenshots\Hades II_<n>.png”（`App.cpp:717`，各实例 `ReturnOfModding\backup\*LogOutput.log*`；符号据 `Ship/Hades2.pdb`）。

- **拦截（发行包，所有角色）**：`src/hack/shot_guard.lua` 在插件首次加载、原版脚本运行之前，用加载器自带的 `rom.memory` 字节补丁（`VirtualProtect` 后写入）把 `App::RequestScreenshot`（RVA `0x64860`）的第一个字节改成 `ret`；先核对该函数的 16 字节开头和两个调用点（`App::ReportBug+0x4ac`、截图键 `InputHandler::HandleInput+0x92`）都是钉死的 Steam v1.143476，不符就不改并报 `off:unpinned_build:...`。截图文件只能从这个请求开始（`SaveScreenshot` 只处理已排队的请求），所以报错截图和截图键都不再写文件；报错流程其余不变，引擎改记 “CheckBugReporter: screenshot was requested, but no screenshot was captured.”（`App.cpp:721`），这就是拒绝计数。加载器在补丁对象被回收时会还原字节，所以对象由协调器 `src/reload.lua` 持有（热更新不替换它）。状态：`H2TReload.shotGuard`，服务器指纹与访客 `dual-probe-state.txt` 的 `shotGuard=`。
- **读回**：`trio shots` 每个实例给出 `shotGuard`、`refused`（上面那行的次数）、`written`/`writtenPaths`（仍写出的截图）、`scriptErrors`，取自该实例自己的 `Ship\Hades II.log`（本次启动以来）。
- **守卫（测试工具）**：`trio run`、`trio reload --owner` 取锁时用 `tools/trace/isolation.py snapshot` 记下真实 `Saved Games\Hades II` 的每个文件（哈希、大小、时间，含 `Screenshots\` 等子目录）和每个目录；`trio run` 结束（实例恢复干净之后）或 `trio release` 时比对。任何新增、删除、内容变化的文件或目录都使这次 run 失败（退出码 3，命令本身失败时保留它的退出码），读回 `savedGames.added/changed/removed/dirsAdded/screenshots` 与 `savedGamesError`，两份快照留在 `<store>\savedgames\violation-<utc>-*.json`。守卫自己跑不了（例如基线丢失）同样失败。离线测试 `tests/trio_savedgames.ps1`（`H2T_SAVED_GAMES_DIR` 指向替身目录）。
- **实机读回**（2026-12-02，`73ce545`，第 5 轮，`tools/trio/live-shotiso.ps1`，视频“截图隔离：原版脚本报错不再往真实 Saved Games 写截图”，key `shotiso/screenshot-refuse`）：三实例 `shotGuard=armed:patched`；`trio fault server scripterror` 后服务器 `scriptErrors=1 refused=1 written=0`，`trio fault 1 scripterror` 后访客 1 同样；两实例日志各一行 `App.cpp:721 CheckBugReporter: screenshot was requested, but no screenshot was captured.`；真实 `Saved Games\Hades II` 13 个文件在每次报错前后、整段命令前后以及 `trio run` 结束的守卫比对中都一致；18/18 通过。报错后实例停住，`trio run` 结束时健康检查重启（`recovered = end: reset safe failed ...`）。
- **未做**：把已知文件夹 Saved Games 整体重定向到实例包内（拦截 `SHGetKnownFolderPath`，同时覆盖存档、`Data Dumps`、`Temp`、设置文件）只能在 `StartApp` 之前做，即重建加载器 `d3d12.dll`（Rust nightly + VS 工具链，换钉死的加载器哈希、发行安装器同步），本任务没有做；崩溃转储等其他写入由上面的守卫发现。

### 锁的时限、延长与到点提醒

- 锁记录 `expectSeconds`、`deadline`、`holderChat`（取锁进程的 `AGENT_SERVER_SESSION`，不在 agent-server chat 里取锁则为空）、`command`（`trio run` 的 `--cmd`；`reload --owner` 记为多步持有）。
- **跑长任务时提前延长**，不要等提醒：

  ```powershell
  .\tools\h2t.ps1 trio lock extend --owner p1 --by 15m   # 只有持有者（同 owner、持有进程还在）能延长
  ```

  截止时间未到时从原截止时间往后加；已超时时从现在算起（`--by` 就是还需要的时间）。每次延长记进锁记录的 `extensions` 和 `lock-events.txt`。
- **到点提醒**：超过 `deadline` 仍未释放时，锁提醒进程往持有者 chat 发一条消息（agent-server 消息卡片：正在跑的回合里插入，空闲时唤起一个回合），内容为已持有多久、预估多久、在跑什么、`extend`/`release` 的命令。之后每 `remindEverySeconds` 再提醒一次（默认 10 分钟；取锁时由环境变量 `H2T_TRIO_REMIND_EVERY` 设定，如 `5m`，1 分钟到 12 小时）。延长后到新截止时间再提醒。每次提醒写进 `lock-events.txt`（`remind owner=... chat=... count=... overdue=...s sent=ok`）。
- **超时不自动释放**：持有者可能还在正常工作，收到提醒的一方自己决定延长或结束。陈旧锁（持有进程已不在）照旧由下一个取锁者回收，陈旧锁不提醒。
- `trio status`/`trio lock` 的 `lock` 读回 `deadline`、`overdue`、`overdueMinutes`、`due`（如 `OVERDUE by 3 min ...` 或 `12m30s left`）、`reminders.count/lastAt`、`watch`；控制页“服务器”面板显示“已超时 N 分钟”和已提醒次数。
- 等锁的一方：`--wait` 时在 stderr 打出 `waiting up to ... for <持有者> (..., deadline ..., OVERDUE by ... | ... left)`；等不到时的报错同样带截止时间和是否超时。

提醒由谁发：轻量常驻进程 `tools/trio/lock-watch.ps1`（每 10 秒查一次锁）。`trio start`/`recover` 启动它，每次取锁也确保它在运行（实例早已常开、没人跑 `recover` 时也有提醒）。它从 `<store>\watch\` 的快照运行（任务检出可能被删），用命名互斥量保证每个 store 只有一个；`lock-remind.json` 记录每个锁令牌发过几次、最后一次何时，先记状态再发送，所以进程重启后不重复提醒，发送失败只记录、到下个间隔再试。不放在 27779 网页进程里：网页是单线程 `HttpListener` 阻塞等请求，加定时器要改 `h2t.ps1` 的主循环，而且网页不在运行时也应提醒。发送走 agent-server 消息接口 `POST $AGENT_SERVER_URL/api/sessions/<holderChat>/messages`（与 `agent_chat send` 同样的消息体）：`agent_chat send`、`agent_coop post --to` 都拒绝发给自己所在的 chat，而提醒进程继承取锁者的环境，正是在持有者 chat 里。离线测试设 `H2T_TRIO_NO_WATCH=1`，不起提醒进程。

### 崩溃或必须重启

```powershell
.\tools\h2t.ps1 trio recover      # 与 start 相同：只启动缺的实例，再把三个窗口平铺并设鼠标穿透
```

服务器还在时只重启缺的访客（按名字取回原席）；服务器不在时先停掉两个访客，按 server → guest1（等席 1）→ guest2（等席 2）顺序重启。`trio run` 开头发现实例不全也会自动 recover。窗口被挪乱时 `trio tile` 只重新平铺。

## 命令

只读：`status`（三个 PID、角色、席号、tick 是否推进、窗口、鼠标穿透、build、锁、网页）、`attach`（同 status，附平铺方案）、`lock`、`fingerprint`、`isolation`、`shots`（截图守卫，见下“真实 Saved Games 守卫”）、`parity [out.md]`。测试前态：`fault server|1|2 scripterror`（该实例一次原版脚本报错，`tools/testpkg/fault.lua`；之后该实例的游戏线程停住，`trio run` 结束时的健康检查会重启它）。

操作：`prepare [Setup.exe]`、`start`/`recover`、`stop`、`tile`、`reload --owner <task> --expect <时长>`、`release --owner <task>`、`lock extend --owner <task> --by <时长>`、`reset [safe|<checkpoint>]`、`reset new <map> [--preset <名>] [--set <path=value>]...`、`checkpoint save|forget|delete <name>`、`checkpoint list`、`state get|set|apply|dump [--seat <n>] ...`（milestone 前态原语，见 `docs/milestone.md`；个人路径须带 `--seat`，经 `Game:SeatPersonalApply` 写该席分区，见 `docs/perseat.md` §8.7）、`boss status|hp|phase|kill|spawns ...`、`screen status|close runclear`（守卫阶段走原版 `Damage`、结算画面，见 `docs/milestone.md` §7）、`enter <map> [timeout]`、`input <1|2> <x> <y> [seconds] [Attack1|Attack2] [aim <deg>]`（写对应访客的 `own-input.txt`，走它的本席路径）、`god <1|2|all> on|off|lock`、`hurt <1|2> <n> [<1|2> <n> ...]`（同一服务器步内依次原版 `Damage`，回读每次的 `frame=` 无敌帧与各席 `recent=` 无敌帧累计，P4）、`strike <1|2> <n> [special]`（该席英雄对最近的必杀敌人一次原版 `Damage`，回读伤害与该席单位施加的效果、弹体）、`loot <LootName>|none`（下一次 `enter`/`door` 的房间奖励为该神祇的祝福，D035 前态；前态必须是原版能到达的：目标房间带原版首局祝福表 `ForceLootTableFirstRun`（如 F_Combat01 = 阿波罗三选项，RoomDataF.lua:1298）且存档 0 次通关时，原版 `SetTraitsOnLoot`（TraitLogic.lua:1794）无论哪位神都给这张表，`enter` 因此拒绝并报 `loot_<名>_unreachable`，不改任何状态；用 `loot none` 取原版首局奖励，或换房间/有通关记录的前态）、`challenge perfectclear|none`（下一次 `enter` 的房间强制完美通关挑战开关：原版房间标志 `ForcePerfectClearSwitch`，`RoomLogic.lua:4954`；原版生成规则仍照常：地图有 `ChallengeSwitchBase`、区域深度 ≥ 5、已解锁 `WorldUpgradeChallengeSwitchesExtra1`；p4 1B，`docs/seat-context.md` §11.14）、`met <LootName>`（前态“本局已见过这位神”：写入原版拾取留下的 `UseRecord` 与该神全部 `PlayOnce` 拾取对话的 `TextLinesRecord`；原版闲聊要求本局 `UseRecord` 为空，所以拾取不再播对话；回读原版判定仍可播的对话数 `eligible`）、`talk <1|2> use [npc]|advance|cancel|choose <k>|vote <k>`、`talk status`、`talk mainline <TextLines> on|off|clear`、`npc queue <NPC> <TextLines> [seat]|spawn <NPC> [seat] [variant]|bring <1|2> <NPC>|list`（对话 D056/D057/D063–D066 与其前态，见 `docs/dialogue.md`）、`godkeep on|off`（前态保护：`reset` 不撤 god，检查点恢复期间房间里的敌人照常行动时席位仍锁血）、`seatctx on|off|status|clear|integrity [seat]|fields [seat] [key ...]`（D047，`docs/seat-context.md`；`fields` 读回每席的世界表英雄字段，P4 §11）、`wallet [seat] [Resource ...]`（每席钱包、世界库存与 `seatPersonal` 行，perseat，`docs/perseat.md`）、`wallet set <seat> <Resource> <n>`（测试包前态：写入该席钱包，剧情钥匙写入世界库存）、`buy start <seat> <WorldUpgrade>|confirm|cancel <seat>|status`（世界购买：在线各席确认后各付原价、世界效果一次，perseat 第二段）、`gift <seat> <npc> <resource> [amount]|status`（送礼；主线档为团队事件）、`latency <1|2|all> <rttMs> [jitterMs]`（每个访客一个中转，可分别设置）、`ready <1|2> normal|drop|delay <s>`、`net <1|2> [drop|pause <s>]`（见下“网络健壮性”）、`mouse [passthrough on|off]`、`bots start|status|stop ...`、`record start <label>|stop`。

- 前态与读回：`env clear`（原版逐波 kill-all 到清场：无必杀、无等船舵、奖励已出现或遭遇完成且出口解锁；Fields 房交替 `env cage` 开笼，O 船房交替 `env wheel`：代表席跑原版船舵 `Game:RunVoteUse`，回读 `wheels=`，P5）、`env kill-all`、`env keep-one`（原版 Kill 掉除生命最多的那个以外的所有敌人，P5 选目标前态；回读 `kept=<id>:<名>`）、`use <席> [对象id|名] | use list <席> | use status`（`Game:SeatUse`，与该席 Use 键同一函数，§13.2）、`aggro status|clear|seed <n>`（敌人选目标读回，§13.1）、`scale status [--timeout s]`（按人数缩放敌人血量的读回：服务器 `scale` 行与每个敌人的 hp/maxHp/pct/base/k/lock，加两个访客视图里同一批敌人的 hp/mhp 与木偶，轮询到一致或超时，`docs/scale.md`）、`leave <1|2>`（该访客按产品路径离开：权威发回该席个人闭包、访客写闭包文件后断开，轮询到写出，D088；`net <席> rejoin` 回来）、`clone <名> <席|身份|random>`（全新身份克隆谁，D088）、`player add|remove <名>`（服务器控制台的名册加入/离线，无客户端的席；开发用，不经过 D087 的入座门）、`enter` 只等待在座的访客（被 `trio net <席> leave` 离开的访客不等，它不挡进房屏障）、`aggro force <敌人> <席>|force off`（测试包前态：该敌人的选目标固定为该席，读回 `why=forced`）、`effect <席> <效果> --from <单位>`（测试包：原版 `ApplyEffect`，数据取原版）、`bossmp status|heroteam <倍率>|notify within|outside <距离> <超时>`（测试包：每席位置/无敌/免推/武器/封锁/变形读回与 `seatWorld`、`seatTimeScale` 行；原生层探针，`docs/seat-context.md` §15）、`serialtrace on [run=..] [cap=..] [include=..] [exclude=..]|pause|resume|status|fault personal on|off|dump <目录>|off`（测试包：权威端运行时执行轨迹，给 `tools/research/serialcheck.py`，D076，`docs/research/serialcheck.md`）、`boss weapon <武器> [--unit <sel>]`（原版 `ForcedNextWeapon`）、`camera`（两个席位窗口的镜头，§13.5）、`reward list|take|choose <席> [...]`、`door <map>`（门后房间，D039 准备）、`exit <1|2> start|confirm|cancel`（经该席访客）、`moves <1|2|all> [n]`（两席同一移动脚本，测延迟）、`config [set <exitVoteSeconds|roomSyncTimeout|presenceSuspectSeconds|presenceOfflineSeconds> <秒> --owner <task> --expect <时长>]`、`config language <lang> [server|guest1|guest2|all]`（见“界面语言”）、`lang [show|lines ...]`（写配置后 reload，status/网页显示生效值；服务器包默认 `exitVoteSeconds = 1`）、`wait ...`（见下）。
- `reset` 与冷启动等价：GameState/CurrentRun 置空的同时把 hub 会话全局恢复为 `/DirectLoad` 冷启动值（`CurrentHubRoom`、`PreviousDeathAreaRoom` 为 nil，`BlockGameplayTimer` false），所以从 run 结束后的 Hub 也能 reset。
- `enter` 等两名访客都在席后让服务器进房；返回服务器 `roomSync`（D036 屏障：两席各自 `ready=<seat>@<t>`）和每个访客自动跟随的结果。
- `bots`（`docs/bots.md`）：两席都写各自访客的 `own-input.txt`，两席都做本地出招配对（`aim.seats.<s>.local`）。
- `record start <label>` 用 OBS 三窗口布局 `trio`（1920×1080：上排两访客各 960×540，下方居中服务器 960×540）。

### 放置英雄（测试包，各任务共用）

- `teleport <1|2> <x>,<y>` / `teleport <1|2> near <对象名|id|seat:n> [距离]`（测试包 `test/teleport.lua`，testing.md 第 8 条：不测走动时用它放置英雄，各任务共用）：服务器上用原版 `Teleport` 把该席英雄放到世界坐标，或放在某对象旁（`DestinationId`、`OffsetX = -距离`，默认 100；对象 = 房间里的 NPC/单位、障碍物、出口门、奖励物件，或另一席的英雄）。读回服务器的新位置、到目标的距离与 `SeatInUseReach`（有则读），再轮询该席访客直到本席英雄的本地位置与权威位置都到了新点（`ownSeat local/authority`，5 s），回报 `snap` 计数前后：本席预测把传送当一次普通的权威纠正。

## 界面语言（D065）

语言是每个窗口的**资产**选择，不是世界状态：每个实例按自己的语言加载原版文本资产（`Content/Game/Text/<lang>/`，`Languages.sjson` 列出 15 种，含 `zh-CN`），三个实例可以各不相同。

- **原版出处**：语言由引擎的本地化模块决定（`Hades2.exe` 选项集 `l|lang=`，说明 “Set the game's language”；启动时 `Localization.cpp:270` 记 `SetLang = <id>`，字体随语言加载，`Fonts.cpp` 记 “Font memory usage for lang <id>”）。正常安装下玩家在设置菜单（`GUI/LanguageScreen.sjson`）选的语言存进引擎设置字段 `Language`（`Hades2.exe` 里与鼠标、镜头等设置字段同表；由字符串推断，未读真实档案验证），档案在真实的 `Saved Games\Hades II`（`ProfileManager.cpp` “Loading default profile …\Saved Games\Hades II Profile1”）。脚本侧只读写：`GetLanguage({})`（`LocalizationLogic.lua:9`）、`SetLanguage(<id>)`（`Debug.lua:79` 的调试键 TestAllLanguages 逐个切换）。
- **trio 的做法**：实例用 `/AllowSaveLoad=false` 启动，不读档案设置，而且档案路径就是用户真实的 Saved Games（D040 不能动）。所以每个实例的语言记在包内 `<package>\<实例>\language.txt`，`trio start`/`recover` 把它作为原版启动选项 `/lang=<id>` 传给该实例（`tools/dual/dual.ps1` `Start-DualInstance`）；没有该文件的实例写入默认 `zh-CN`。
- `trio config language <lang> [server|guest1|guest2|all]`（默认 `all`）：`lang` 必须是原版 `Languages.sjson` 里的 id。写 `language.txt`；正在运行的实例经测试探针调用原版 `SetLanguage` 立即切换（`tools/dual/lang.lua`，`lang-set.txt` → `lang-status.txt`），10 秒内读回不是新语言就重启该实例（按新的 `/lang=`）。返回每个实例的 `method`（`live`、`restart`、`next-start`）和读回。
- 读回：`trio status` 的 `instances.<名>.language` 与 `trio lang`：`configured`（language.txt）、`current`（该窗口原版 `GetLanguage`）、`engine`（本进程游戏日志最后一条 `SetLang =`）、`glyphErrors`（日志里 `missing font`/`out of SpriteFont` 行数，缺字时出现）、`uiText`（H2T 文案表：`lang=… missing=<缺键数>`）。
- `trio lang show <实例|all> <文本键> ...`：在该窗口用原版 `GetDisplayName` 解析原版文本键，返回 `key/lang/text`；`trio lang lines <实例|all> <TextLines名>`：同样解析一组原版对白的每一行（行键 = `Cue` 去掉 `/VO/`，即原版文本 id，如 `Zeus_0097`）。用于读回“访客按本窗口语言显示的字串”。

协议只传键（`docs/view-protocol.md` “文本与语言”）；H2T 自己的上屏文案在 `src/ui/strings.lua`（见 `docs/guest-view.md` “文案与语言”）。离线测试 `tests/trio_lang.ps1`、`tests/lang.lua`；实机 `tools/trio/live-lang.ps1`。

## 控制页（D052）

`trio start`/`recover` 启动服务器时自动带起 `http://127.0.0.1:27779/`（`h2t.ps1` 的控制页，`H2T_TRIO_WEB_PORT` 可改端口；端口被别的服务占着时 `status.web.state` 报出，不抢占；`USERPROFILE` 指向服务器 profile，从 `web\tools` 快照运行）；已在运行就复用，`status.web` 读回地址与是否在线。首屏“服务器”面板每 3 秒读 `GET /api/trio`：三实例 PID/角色/席/心跳/build/穿透，名单，两席连接、输入→权威/输入→本地/回执延迟、本席误差与朝向中位数、中转往返与抖动，当前房间、敌人、进房屏障、跨图投票、伤害作用域、席位上下文（服务器探针报出 `seatCtx` 前显示“未提供”），两名访客的隔离计数，锁的持有者与时长。按钮 `reset`、`enter`、`latency`、`mouse`、`reload`、`recover` 走 `POST /api/trio/action`，与 CLI 同一后端；`reload` 由页面取锁（owner `page`，预估 5 分钟，无提醒 chat）、做完即释放，锁被占用时返回 409 并报出持有者与截止时间。

## 对等性读回

`trio parity [out.md]` 从文件读回（不调用游戏），把两席放进同一张表，并按 D048 判定：

- 本席误差（`ownSeat errMedian/P95`）、本席朝向误差（`ownFacing angleMedian`）、瞄准夹角（bots `aim.seats.<s>` 中位/p90）、本地出招与权威朝向差；
- 输入→本地画面、输入→权威生效、回执延迟（`ownInput localLatencyMs/authLatencyMs/ackLatencyMs`）；
- `view check own`（`tools/trace/trace.py own_check`）、他席名牌和本席箭头（`puppet`/`ownHero` 的 label 字段）、隔离计数（自上次 reset 的增量）、伤害数字（访客 `dmgText` 与服务器 `textBy`）；
- 进房屏障中两席各自的就绪时间（服务器 `roomSync ready=<seat>@<t>` − `startedAt`）。

判定：每席位置误差中位数 ≤ 1，瞄准夹角中位数 < 15°，`gatePersist`/`gatePlatform` 增量 0，`viewLocal foreign` 0。

## 测试

- `tests/trio_lock.ps1`（离线，`H2T_TRIO_FAKE_GAME=1`）：两个并发 reload 只有一个拿到锁、未带 `--owner` 的 reload 被拒、他人不能释放、陈旧锁回收并记录、`trio run` 在命令失败/抛错时释放并传出退出码、并发两个 run 只有一个执行、`--wait` 等到释放、被杀的 run 由下一个取锁者回收；缺少 `--expect` 被拒、时长解析、`deadline = 开始 + expect`、只有持有者能 `extend`（超时后从现在算）、到点恰好提醒一次、间隔到了再提醒、延长后到新截止再提醒、发送失败不立即重发、释放后不再提醒、无 chat 不发送、`--wait` 提示带截止时间、陈旧锁不提醒且照旧回收、同一 store 第二个提醒进程退出（注入时钟与发送函数，不真等待）；三个角色的插件配置（`serve`/`play`、端口 27780/27781/27782、`guestView`）与 dual 角色不变；三块平铺在工作区内互不重叠。
- `tests/trio_milestone.ps1`（离线，替身服务器应答状态通道）：`state get/set/apply/dump`、预设同步、新 wait 条件、`checkpoint list/forget/delete`、`reset new` 参数检查。Lua 侧见 `docs/milestone.md`。
- `tests/test_trio_parity.py`（离线）：合成的三实例文件上，对等时表格完整且判定通过；席 2 误差超限或有持久化写入时只报席 2。

## 按状态等待（D053）

实机脚本禁止用固定 `sleep`/`Start-Sleep` 推进游戏流程，只能用 `trio wait`：每 100 ms 轮询读回，条件成立立即返回（`ms` 为耗时、`value` 为读回值），超时以退出码 2 失败并打印当时的读回。

```powershell
.\tools\h2t.ps1 trio enter F_Combat01
.\tools\h2t.ps1 trio wait barrier=running --timeout 30
.\tools\h2t.ps1 trio bots start --seconds 120     # 清场的第一帧就结束（不跑满 --seconds）
.\tools\h2t.ps1 trio wait cleared --timeout 120
.\tools\h2t.ps1 trio wait reward                  # value = 奖励 id
```

| 条件 | 读回 |
| --- | --- |
| `room=<名>` | 服务器 `dual-fingerprint.txt` 的 `room` |
| `barrier=<phase>` | 服务器 `status.txt` 的 `roomSync phase`（`running`、`waiting` 等） |
| `cleared` | 遭遇完成（`encounterDone=true`） |
| `reward` | `reward list 1` 中第一行 `reward id=`，返回该 id |
| `menu <席>` | `reward list <席>` 出现 `menu source=… input=ready`（席 1 原版菜单已在等输入且允许输入；`input=waiting` 时按下不被接受）或 `option name=`（访客席份额已打开） |
| `door=unlocked` | `exitsUnlocked=true` |
| `dialogue=idle` / `dialogue=playing` | 服务器探针 `dual-dialogue.txt`：原版 `PlayingTextLines`（NarrativeLogic.lua:243/302）为 false / true；行内带最近一次 `PlayTextLines` 的 `textLines.Name`、状态变化的 tick 和累计次数。领奖：`reward take` → `wait dialogue=playing --timeout 5`（未播放则超时，记为无对话）→ `wait dialogue=idle` → `wait menu <席> --timeout 5` |
| `seat-ready <席>` | `roomSync ready=` 含该席 |
| `exit=<go\|void\|timeout>` | 等待开始后出现的新 `exitLast`，且 `result` 相同 |
| `textline=<名>` | 服务器 `GameState.TextLinesRecord[名]` 为 true（经 `trio state get`，`docs/milestone.md`） |
| `upgrade=<名>` | 服务器 `GameState.WorldUpgrades[名]` 为 true |
| `resource <席> <名> <op> <n>` | 该席钱包；每席钱包（perseat）落地前只有席 1 = 原版 `GameState.Resources`，其他席拒绝 |
| `field <path> <op> <value>` | 任一 `GameState`/`CurrentRun` 字段；op 为 `== != >= <= > <`，缺失的计数按 0 比较 |
| `map=<名>` | 服务器当前地图，Hub 房间优先（`CurrentHubRoom`） |
| `guests=<地图>` | 两名访客的本地房间、视图房间都是该地图且实例已对齐 |
| `credits=done\|scroll\|rolling\|none` | 片尾（三端，[story](story.md) §3）：`done` = 权威 `CurrentRun.PlayedTrueEnding`（PresentationBiomeI.lua:2465）且两窗口滚动跑完；`scroll` = 权威与两窗口都在滚动；`rolling` = 都在 `EndCredits01`；`none` = 权威不在 |
| `flashback=on\|back\|none` | 回忆房（三端，[story](story.md) §2）：`on` = 权威扮演中、扮演者窗口 `own=form`、其余窗口 `own=hidden`；`none` = 权威无回忆、每个窗口 `own=self` |
| `vote=<phase>` | 服务器 `status.txt` 的 `exitVote phase`（`idle`、`voting`） |
| `presence <席> <状态>[/<原因>]` | 服务器 `status.txt` 的 `presence seat=<席>`：`online`/`suspect`/`offline`，可带最近一次转换的原因（`joined`、`heartbeat`、`heartbeat-timeout`、`closed`、`offline-msg`），D080 |
| `talk=<idle\|playing\|advance\|choice\|decided>` | 任一席：服务器 `talk phase` / 某席 `talkLine wait` / 某席的选择已有结果（`docs/dialogue.md`） |
| `talkline=<n>` | 服务器上某一席的对话显示第 n 行 |
| `talkseat <席> <状态>` | 该席自己的对话（D063）处于 idle/playing/advance/choice/decided |
| `talkline <席> <n>` | 该席的对话显示第 n 行 |
| `talkview <席> <n>` | 该访客窗口画出对话第 n 行（`view-status.txt` 的 `talkView shown=true n=<n>`） |
| `boss <field> <op> <value> [--unit <sel>]` | 守卫单位行（`stage`、`hp`、`pct`、`dead`、`phase`、`invulnerable`、`spawnedDone` …），没有则房间行（`completed`、`exitsUnlocked`、`cleared` …），再没有则画面行（`runClear`）；`docs/milestone.md` §7 |

## 在线状态（D080）

服务器按每席上行流的最后到达判定在线（[network.md](network.md#上行流与在线状态d080)）。测试命令（测试工具，`tools/trio/presence.ps1`）：

- `trio presence [<席>]`（只读）：服务器 `status.txt` 的 `presence` 行（`state`、`reason`、`last`、`gap`、`maxGap`、`transitions`、`trail`、`longGaps`）、`presenceConfig`（超时与在线席）和代表席（`bodies ... representative=`）。
- `trio crash <1|2> freeze`：挂起该访客游戏进程的全部线程（`NtSuspendProcess`）。socket 保持打开，不再发出任何帧，也不发离线消息——等同原版报错对话框卡死；远端断电断网在服务器看来一样。只有心跳超时能发现它：`suspect` → `offline`（`heartbeat-timeout`），服务器随即关闭该连接。`trio crash <1|2> resume` 恢复。
- `trio crash <1|2> kill`：强杀该访客进程，不发任何告别。同机时 Windows 替它关闭 socket，延迟中转随即关闭服务器侧连接，所以服务器立刻看到 `closed`（不改中转去伪造半开连接）。
- 命令只做动作，读回用 `trio wait presence <席> <状态>[/<原因>]` 轮询。挂起或强杀后先强杀（或 resume）再 `trio recover`，让常驻三实例回到健康状态（被挂起的访客心跳文件不再更新，`trio run` 结束时的健康检查也会把它重启）。
- `trio config set presenceSuspectSeconds|presenceOfflineSeconds <秒> --owner <task> --expect <时长>` 改超时（与 `exitVoteSeconds` 同一机制）。

离线测试 `tests/trio_presence.ps1`；实机 `tools/trio/live-presence.ps1`（挂起、强杀、离开、换房四项）。

### 在线状态实机读回（2026-12-02，`8c04640`，第 4 轮，视频“在线状态第 4 轮”）

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| 卡死（心跳超时） | `enter F_Combat01` → `env clear` → 席 1 领奖 → `door=unlocked`；两席 online | `trio crash 2 freeze` | 席 2 `trail=online:joined,suspect:heartbeat-timeout,offline:heartbeat-timeout`（挂起后约 3 s suspect、再约 7 s offline）；`netClosed 2:2:heartbeat_timeout`；席 1 转换次数不变；代表席 1；随后席 1 单独 `exit 1 start` → `result=go reason=all_confirmed`，下一房屏障 `ready=1@… wait=none timedOut=false`。结束：强杀 + `trio recover`，席 2 `online/joined` |
| 强杀 | 两席 online | `trio crash 2 kill` | 24 ms 内 `offline/closed`（同机 Windows 关 socket，中转随即关服务器侧）；`trio recover` |
| 正常离开 | 两席 online | `trio net 2 leave` | 立即 `offline/closed`；`trio net 2 rejoin` 后 `online/joined` |
| 读图 | 检查点 `presenceCleared` → 席 1 领奖 → `door=unlocked` | 席 1 `exit 1 start`（1 s 到点，两席过门、两访客都读下一房） | 两席转换次数不变（1→1、8→8），出门后没有 ≥ 0.5 s 的到达间隔（`longGaps` 无新条目），`maxGap=0.382`：读图期间访客帧回调与上行流都不停（审计 B #9 的疑问由此读回关闭） |

第 1 轮：前三项通过，读图项脚本等错了投票结果（trio 包 `exitVoteSeconds = 1`，应等 `timeout`）。第 2、3 轮：别的分支热更新到本分支的席位对象上导致 reload 超时，脚本未运行（见[模块](modules.md#常驻状态格式热更新边界)）。

## 网络健壮性（测试开关，审计 B #3/#4）

`trio net <席>` 只读：服务器 `net seat=<席>`/`netClosed`/`roomSync` 行、房间，和该访客的 `net-test-state.txt`（`tools/dual/guest-probe.lua` 写：连接、重连次数、暂停、最新 snap2 tick、本席 ack 与当前输入脚本（run）的误差统计）。

- `trio net <席> drop`：该访客关闭自己的连接（`Play:step` 1 s 后自动重连）。轮询到访客重新 `joined`、服务器该席的 `conn` 变了、且 `ackConn == conn`（ack 属于新连接）才返回，20 s 超时失败。
- `trio net <席> leave` / `rejoin`：该访客关闭连接后**不再自动重连**（名册保留该席、离线，在线状态立即 `offline`/`closed`），直到 `rejoin`。`leave` 轮询到服务器没有该席的连接、访客不在 `joined` 才返回；`rejoin` 轮询到访客重新 `joined` 且回执属于新连接。用于“某席断线不回来”的前态（P3 席 1 断线测试）。
- `trio net <席> pause <秒>`：该访客停读 socket 这么久（输入照发）；同时服务器对该席连接停止写出同样久（`net-stall.txt`，`tools/dual/authority-probe.lua`，读照常）。后者是必要的：每个访客前面的延迟中转（`tools/dual/latency.py`）无限缓冲，访客只停读时服务器端一个字节也不会积压（实机 #4：`pending` 始终 0）。轮询到两边都结束、访客的 `highTick` 追上服务器 tick（差 ≤ 5）才返回；结果里 `lastPaused` 是暂停末尾的读回，`stall` 是服务器侧的 `peakPending`、`replaced`、`closedDuring`。

整套实机读回：`h2t.ps1 trio run --owner <task> --expect 15m --cmd "& .\tools\trio\live-netfix.ps1 -Out <dir>"`。

## 实机读回（2026-12-01，`bb7f8e7`，`tools/trio/live-parity.ps1`，视频 trio 最终读回）

每项按 D035 写成“前态 → 一个被测动作 → 后态读回”：

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| 进房屏障 | `reset safe`（F_Reprieve01，两席在席） | `trio enter F_Combat01` | `roomSync reason=ready`：两席就绪 +0.38 s（三轮 0.38/0.38、0.38/0.33、0.38/0.38），等两席都 ready 才放行；两访客都自动跟随并对齐同一 inst |
| 战斗对等（bots 只用于战斗指标） | 进房后 `god all lock` | `trio bots start --aim target`，到清场 | 三轮：本席位置误差中位 0.00、朝向误差中位 0°（一轮席 2 13.1°）、出招与目标夹角中位 0°（p90 0–47°）、`view check own` 两席通过、他席名牌 1/1 与本席箭头、隔离 rejected/persist/platform/foreign 两席 0、服务器伤害数字 shown = 命中数；命中/击杀数轮间互有高低，无系统差 |
| 延迟 | 安全房、两席静止 | `trio moves all 10`（同一移动脚本） | 输入→本地画面 7.1/7.0 ms，输入→权威 112.3/111.9 ms（p95 167.3/167.1），两席一致 |
| 投票超时 | 检查点 `trioCleared`（`env clear` 后存）→ 席 1 领奖 → `wait door=unlocked` → `trio door` | 席 1 `exit 1 start`，席 2 不表态 | `exitLast result=timeout elapsed=1.005 reason=deadline`（`exitVoteSeconds=1`），过门 |
| 投票通过 | 同上（`reset trioCleared` 恢复） | 席 2 发起、席 1 确认 | `result=go elapsed=0.896 reason=all_confirmed`，过门 |

三窗口平铺、鼠标穿透（`exStyle 0x08080120`）、三个 tick 推进、席位读回 guest1→1、guest2→2 见 `trio status`。

### 席 1 与席 2 的对称性（D049，P3 已消除结构特例）

两名访客在客户端完全同构。服务器侧原来的 5 项席 1 特例，P3 的处理（`docs/seat-context.md` §10）：

1. 输入路径：一条每席输入路由（`Game:InputChannel`），原版采样器只是“原版单位那一席的通道”；回执 `Game:InputApplied(seat)`。
2. 敌人 AI 只瞄准 `CurrentRun.Hero`：P5 已改为在在线存活席中按 80/20 规则选目标（`docs/seat-context.md` §13.1）。原版单位那一席倒地不再特殊结束整局：倒地按席记录（`hack/down.lua`），全员倒地才走原版死亡。
3. 奖励：每席同一路径（各自份额，第一次领取解锁出口，所有在线席领完物件才消失）。
4. 伤害作用域：对任何席生效。
5. 服务器镜头：服务器不做显示（D078）；各席窗口框住全部在线存活席（§13.5）。

实机对称读回见 `docs/seat-context.md` §10.8（`tools/seatctx/p3-live.ps1`）。
