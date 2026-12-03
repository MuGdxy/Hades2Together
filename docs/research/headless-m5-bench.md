# 第 5 版 M5.1 本地无头 CLI 实机基准与 M5.2 加载器重编验收清单（D111）

> **实测时间**：2026-12-03 UTC（作业 `NoKZrRpoSYSr` / `m51-cli-bench`，经 Trio 1 锁队列串行执行，零抢占、零修改真实存档）  
> **运行底座**：Steam 正版 `Ship\Hades2.exe` v1.143476（一字节未改，绝未触碰 SteamStub `.bind`）+ 现有已签入的 `d3d12.dll`（`native/host-input` 构建产物，SHA-256 `F8290228E5EB8E8A19DECEC1BD2C5524F17FD55C85C6BBA8D418E4A1365AAE53`，含 `H2T_SAVED_GAMES_DIR` 重定向）+ 本分支 `src/`（启用 `headlessAudioStub = true`、`authWeb` 端口 `27851`、权威端口 `27850`、`h2tSaveEnabled = false` 只读模式）。  
> **重要口径标注**：本次实机采集的是 **「纯引擎 CLI 开关 + Lua 静音语义桩 + 现有加载器（未含 `native/headless/loader.patch` H1–H6）」** 的真实基线；H1 WARP 软件适配器放行、H2 隐藏窗口解禁、H3 `App::Update` 泵、H4 Null Render 与 H5 Null Texture（目标单房 VRAM `< 80 MB`）已完成 C++20 模块编译与单测，待合入 `native/headless/loader.patch` 重编 `d3d12.dll` 后补测终版无卡/低显存数据。

---

## 1. M5.1 实机 CLI 对比基线（独立隔离目录，直入 `F_Reprieve01`）

三组均由 [`tools/headless/launch_authority.ps1`](../../tools/headless/launch_authority.ps1) 在独立临时目录启动，等待权威内置 HTTP `GET http://127.0.0.1:27851/api/status` 返回 `HTTP 200`（`authWeb.state == "listening"`, `shotGuard == "armed:patched"`），静置 10 秒后连续采样 5 次（间隔 2 秒）取均值：

| 指标 | `baseline`（默认 CLI，原桌面视口） | `headless_cli`（全量 §1.4 低开销 CLI，原视口） | `headless_cli_960x540`（全量 §1.4 CLI + `960×540`） | 相对 `baseline` 变化（最优项） |
| :--- | ---: | ---: | ---: | ---: |
| **`authWeb /api/status` 就绪耗时** | `29.62 s` | `17.89 s` | **`16.85 s`** | **-43.1%（快 12.77 s）** |
| **GPU 专用显存（VRAM）** | `3,703.3 MB` | `1,870.2 MB` | **`1,370.0 MB`** | **-63.0%（省 2,333.3 MB）** |
| **私有提交内存（Private Commit）** | `5,739.3 MB` | `3,693.8 MB` | **`3,250.8 MB`** | **-43.4%（省 2,488.5 MB）** |
| **工作集内存（Working Set RAM）** | `1,667.7 MB` | `1,575.4 MB` | **`1,524.4 MB`** | **-8.6%（省 143.3 MB）** |
| **整机 CPU 占比（归一化）** | `3.08%` | `3.77%` | `3.80%` | 持平（当前未合入 H4 Null Render） |
| **引擎视口（`VIEWPORT`）** | `2940×1846` | `2940×1846` | **`960×540`** | RenderTarget 显存再省 `500.2 MB` |
| **已加载资源包总量（`Package Loaded`）** | `2,562 MB`（1080p） | `1,184 MB`（720p） | **`1,184 MB`**（720p） | **-53.8%（省 1,378 MB）** |
| **音频初始化（FMOD / `.bank`）** | 初始化 Realtek WASAPI + 加载全部 `.bank` | 彻底跳过（`AudioManager::Initialize` **`0.000001 s`**） | 彻底跳过（`0.000001 s`） | **0 音频设备依赖、0 `.bank` 加载** |
| **视频解码（`/DisableBinks=true`）** | 开启 | 关闭 | 关闭 | 可安全剥离 2.66 GB `Content\Movies` |
| **`authWeb /api/status` 存活** | `true`（`errors=0`） | `true`（`errors=0`） | `true`（`errors=0`） | 3/3 全部健康 |

### 关键日志实证（摘自 `m51-headless_cli_960x540.log`）
- **720p 资源强制生效**：`Program.cpp:3347 INFO| Using 720p packages because UseLowResAssets = true`
- **零音频设备初始化**：
  - `LaunchScreen.cpp:154 INFO| AudioManager::Initialize took 0.000001s`
  - `AudioManager.cpp:964 INFO| Audio output is disabled. Skipping bank: Launch / GUI / GUI_Mouse ...`
- **全量 34 个低开销参数被 `OptionSet.cpp:158` 100% 识别无报错**（含 `/skipzpass`、`/MaxWorkerThreads=2`、`/MSAA=false`、`/DrawBloom=false`、`/EnableVfx=false`、`/VfxFrameCap=0`、`/Max3DShadows=0`、`/AllowSaveLoad=false`、`/EnableCloudSaves=false`、`/UseAnalytics=false`、`/CheckForCrashReports=false`、`/AssetErrorAsserts=false` 等）。

### 真实存档完整性铁证（`C:\Users\81946\Saved Games\Hades II`）
- 启动前快照：`fileCount = 13`
- 连续完成 `baseline`、`headless_cli`、`headless_cli_960x540` 三次实机启动后快照：`fileCount = 13`
- 逐文件 SHA-256 比对：**`equal = true`（13/13 完全一致，零污染）**

---

## 2. 一键本地开房模式（`launch_authority.ps1 -WithClient`）

针对希望在自己电脑本地开房的玩家，[`tools/headless/launch_authority.ps1`](../../tools/headless/launch_authority.ps1) 提供可选开关 `-WithClient`（及 `-WaitForClientExit`）：

1. 启动器在后台以隔离目录（`H2T_SAVED_GAMES_DIR` + `H2T_INSTANCE_ID` + `H2T_HEADLESS=1`）拉起隐藏无头权威端；
2. 轮询 `http://127.0.0.1:27781/api/status` 直至权威 HTTP 200 就绪；
3. 紧接着以正常前台窗口拉起玩家自己的客机本体（强制注入 `H2T_HEADLESS=0` 保持原版全画质与音效），自动指向 `127.0.0.1:27780`（`H2T_SERVER_ADDRESS=127.0.0.1`、`H2T_PLAYER_PORT=27780`）；
4. 若启用 `-WaitForClientExit`，玩家关闭游戏后启动器自动清理后台权威进程，体验等同单窗原生开房且无需第二套账号。

```powershell
# 离线预览双进程计划（不拉起游戏）
.\tools\headless\launch_authority.ps1 -DryRun -WithClient -WaitForClientExit -InstanceId myhost

# 实机一键本机开房
.\tools\headless\launch_authority.ps1 -WithClient -WaitForClientExit -InstanceId myhost
```

---

## 3. 指标边界与下一步重编 `d3d12.dll` 测 WARP / Null-Texture 清单

| 阶段 | 已验证项 | 待重编 `d3d12.dll` 后实机验证项 |
| :--- | :--- | :--- |
| **M5.1（本次已完成）** | 纯 CLI 组合实测（冷启 `-43.1%`、VRAM `-63.0%` 降至 `1,370 MB`、Commit `-43.4%`、FMOD `0.000001 s` 跳过）；`native/headless/` H1–H6 C++20 零警告编译 + DLL 15 导出 + C++/`ctypes` 契约全绿；Lua `headless_audio.lua` 静音 `PlaySpeech` 语义桩与 `reload.lua` `App::Update` 泵全绿；`launch_authority.ps1`（含 `-WithClient`）`-DryRun` 与实机采集全绿 | — |
| **M5.2（重编加载器后）** | — | 1. 在 `Hell2Modding` 检出目录按 [`native/headless/README.md`](../../native/headless/README.md) 叠合 `native/host-input/loader.patch` + `native/headless/loader.patch`，重编 `d3d12.dll`；<br>2. **H1 WARP 探针**：设置 `H2T_HEADLESS=1 H2T_HEADLESS_ALLOW_WARP=1` 并在无硬件 GPU / 强制 WARP 环境下验证通过 `initRenderer` 与 `AddDeviceFast`；<br>3. **H2 + H3 隐藏窗口满速探针**：`HideAuthorityWindow=$true`（`SW_HIDE`）下验证 `world/wall >= 0.98`、`tickHz >= 19.5`、`rom.data.h2t_headless_status().appUpdatePump == true` 且 `H2TReload.pumpMode == "app_update"`；<br>4. **H4 + H5 终版资源基线**：验证战斗房 `F_Combat01` 下 `EntityCommandBuffer` 与 `EnemyAILogic` `NotifyOnAnimationTimeRemaining` 零回归、单房 **VRAM `< 80 MB`**、**RAM `< 800 MB`**、L2 裁剪版 `Content/`（~0.68 GB，仅留 `.pkg_manifest`）全流程跑通；<br>5. **H6 并发多开**：验证同时拉起 2+ 实例且不调用外部 `Close-DualMutex` 时 `Local\sg_Hades II_<id>` 零冲突。 |
