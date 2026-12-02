# 录制（OBS，测试工具）

`tools/media/` 用 OBS 录下常驻三实例（`docs/trio.md`）的 Hades II 窗口，作展示材料。验收仍以 CLI 读回为准（D038），视频不作判定依据。不碰游戏输入，也不操作 OBS 界面：全部经 obs-websocket v5（`127.0.0.1:4455`，不需要密码）。

```powershell
.\tools\h2t.ps1 trio record start <标签>   # trio run 内；布局 trio
.\tools\h2t.ps1 trio record stop
.\tools\h2t.ps1 record status
.\tools\h2t.ps1 record stop          # 返回文件、时长（ffprobe）、大小、3 帧平均亮度
.\tools\h2t.ps1 record probe <视频>  # 同上，只读文件
```

- 布局只有 `trio`（`docs/trio.md`）：画布 1920×1080，上排两访客各 960×540，下方服务器。30 fps，x264 8 Mbps，MP4。双实例的 `dual`/`guest`/`authority` 布局与 `h2t.ps1 record start` 随双实例拓扑删除（P3、D062-2）。
- 默认输出 `%USERPROFILE%\Hades2Together\media\recordings\<标签>-<日期>_<时间>.mp4`；状态文件 `...\media\record-state.json`（`H2T_MEDIA_ROOT` 可改根目录）。
- 窗口来自 trio 包的 PID 文件（`trio start` 启动的三个实例）。
- 控制页“录制（OBS，测试工具）”面板：停止 / 状态，调用同一后端（`GET /api/record`、`POST /api/record/action?op=stop`）；开始录制用 `trio record start`。

## OBS 配置的边界

- 只用名为 `H2T` 的场景集合、配置文件（profile）和场景。OBS 没在运行时，`record start` 先在 `%APPDATA%\obs-studio\basic\` 下建好 `scenes\H2T.json` 与 `profiles\H2T\basic.ini`（已存在则不动），再以 `--collection H2T --profile H2T --minimize-to-tray --disable-shutdown-check --disable-updater` 启动 OBS。录制目录、文件名格式、画布大小都写在 H2T 配置文件里。
- OBS 已经在运行而当前集合或配置文件不是 H2T 时，命令拒绝执行（切换集合会让 OBS 重写用户自己的集合文件）。
- OBS 启动或退出时会改写全局的 `user.ini`（当前集合/配置文件）、`global.ini` 与 `plugin_config\obs-websocket\config.json`（设置不变也会重写字节）：启动前备份，`record stop` 关闭 OBS 后按备份恢复，并在结果 `globalConfig` 里列出哪些被改过、是否已恢复。`userObsFilesUnchanged` 比对其他集合与配置文件的哈希。
- `record stop` 删除本工具建的窗口捕获源；OBS 若是 `record start` 启动的就关掉它（WM_CLOSE，30 秒不退才结束进程）。
- **崩溃检测标记**：OBS 30+ 在 `%APPDATA%\obs-studio\.sentinel\` 放一个 `run_<uuid>` 文件表示“正在运行”，正常退出时删掉。被强杀的 OBS 会留下它，下次启动弹“OBS Studio Crash Detected”模态框，obs-websocket 一直不应答（`--disable-shutdown-check` 挡不住，2026-12-02 实机）。所以：启动 OBS 前、以及 `record stop` 不得不结束进程之后，若没有 obs64 在运行，就删掉这个目录里的 `run_*`（只动这个目录）。websocket 等待超时或 OBS 在跑却不应答时，报错里带上 OBS 各窗口的标题（如 `OBS Studio Crash Detected`）。实现是 `clear_stale_sentinels`（与 doorfid 收敛为一份）；离线测试 `tests/test_media_obs.py` `SentinelTests`、`SentinelLaunchTests`。

## 两个同名窗口

两个实例的窗口标题、窗口类和 exe 名都相同（`Hades II`、`Hades2.exe`），OBS 的窗口捕获按这三项匹配，分不出来。建源时把另一个实例的窗口临时改名（`WM_SETTEXT`，`Hades II H2T-hold`），新源绑定到唯一的 `Hades II` 窗口并出现画面后立即改回。已绑定的窗口捕获保留窗口句柄，之后标题相同也不会换绑；实例重启后需要重新 `record start`。改名只改标题文字，不发送输入。捕获方式为 Windows Graphics Capture（`method=2`），窗口被遮挡也能录。
