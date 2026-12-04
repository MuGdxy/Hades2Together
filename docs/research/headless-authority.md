# 第 5 版「无头权威端 / 云端常驻专用服」技术可行性深度调研（D109）

> **调研基准**：Steam 零售版 `Hades II`（`Ship\Hades2.exe` v1.143476，`6,432,432 B`，SHA-256 `A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC`；配套完整调试符号 `Ship\Hades2.pdb`，`37,187,584 B`，18,787 个函数/数据符号），以及本仓库 `h2t-development @ 0ea5a2f`（含 D083 `h2t_save`、D104b `authlean`/`AuthSink`、`native/host-input` 补丁架构与 `tools/trio` 实机基准数据）。  
> **证据来源**：所有 PE 节/导入表、PDB 符号 RVA、x64 反汇编指令、字符串与 `Content/` 磁盘统计均由本仓库离线只读取证脚本 [`tools/research/headless_binary_audit.py`](../../tools/research/headless_binary_audit.py)、[`tools/research/headless_deep_inspect.py`](../../tools/research/headless_deep_inspect.py) 与 [`tools/research/headless_forensics.py`](../../tools/research/headless_forensics.py) / [`tools/research/headless_forensics_3.py`](../../tools/research/headless_forensics_3.py) 实测提取，**无猜测推断**。

---

## 0. 核心结论前置（Executive Summary）

### 0.1 正面回答核心问题

> **问题**：我们能否租便宜的**无 GPU 云服务器**（优先 Linux + Wine/Proton，其次 Windows）7×24 跑 Hades2Together 权威端？

**分层结论：原版二进制不行；加 ~150–300 行原生 C++ Hook 后技术上可行；但真正卡死「官方/公共多租户 7×24 云托管」的不是图形，而是 SteamStub v3.1 DRM（`.bind` 节）与 Valve SSA 合规红线。**

| 层面 | 可行性 | 关键硬证据（均已反汇编/源码核实） |
| :--- | :--- | :--- |
| **原版 `Hades2.exe` 直接无卡运行** | **不可行** | 100% 纯 D3D12（零 D3D11/Vulkan/OpenGL），且在 `getAvailableAdapters`（`0x1F3D6`）、`AddDeviceFast`（`0x1F707`）、`AddDevice`（`0x202D8`）三处硬编码过滤 `DXGI_ADAPTER_FLAG_SOFTWARE`（`0x2`），无硬件 GPU 直接报 `"The only available GPU with compatible feature level found was a software adapter. Early exiting"` 退出。 |
| **加原生 C++ Hook 后在无卡服务器运行（Windows WARP / Linux Wine+Lavapipe）** | **技术可行** | 在既有 `Hell2Modding` / `native/` 补丁体系下，仅需 6 处精准 C++ Hook（放行软件适配器 `GetDesc1`、解除 `WindowsMain` `0x1B9A0` 最小化停帧、将 H2T 泵迁至 `App::Update`、短接 `RenderCommands::Run`、以 1×1 共享占位纹理拦截 `ReadTexture2D` 释放 ~1.4 GB 显存、隔离 `CreateMutexA`），再叠加上引擎自带的 `/DisableAudio=true /DisableBinks=true /UseLowResAssets=true`，即可实现近零显存、免声卡、低 CPU 的逻辑权威。 |
| **官方自建公共 7×24 多租户云服（对外收租/免费公服）** | **合规受阻** | Steam 版 `Hades2.exe` 被 Valve **SteamStub v3.1**（`.bind` 节，234 KB，熵 7.959，入口点 `0x6654310`）加壳，且无 `ISteamGameServer` / 无 SteamCMD 专用服 AppID。去壳分发或单号多机并发均违反 Valve SSA 与著作权边界。 |
| **亲友团/社区自建（BYO 正版目录）7×24 专用服** | **完全可行** | 用户自备正版游戏文件与单机登录态（Steam 客户端单机多开已由 `trio` 实机证实，或采用无 SteamStub 的 Epic 零售版），配合 H2T 开源 Docker/托管网关 + 空房 `h2t_save` 自动休眠，单机可低成本托管多房。 |

### 0.2 推荐的双轨产品架构

1. **公开发行主线（零租金、零合规风险）→ 方案 4：可迁移主机 + `h2t_save` 云/对象存储漫游 + D108 Steam Lobby**  
   - 权威仍跑在当前在线玩家的 PC 上（无需官方租任何重型云主机），利用 D083 [`src/hack/h2t_save.lua`](../../src/hack/h2t_save.lua) 几百 KB 级增量世界+分席存档，在原房主离线时由下一位上线的队友拉取 `h2tsave.cur` 接棒开房，达成玩家视角下的「**永久不断档共享档**」，运营成本趋近于 0。
2. **重度亲友团 / 社区自建常驻服（BYO 模式）→ 近期方案 3 + 远期方案 1**  
   - **近期最快落地（M5.1–M5.3）**：**方案 3（单张低配 GPU 云 / 玩家闲置主机单机多开 + `200×120` 极小窗口 + `authlean` + 空房 `h2t_save` 休眠）**，单张 24 GB L4/RTX 5060 配合 Null-Texture C++ 补丁后可同时承载 **12–20 活跃房**（叠加空房休眠可注册上百个固定团）。
   - **远期最低单房月成本（M5.2 成熟后）**：**方案 1（Linux 无卡云服务器 + Wine/Proton + Xvfb + vkd3d-proton + Lavapipe + C++ Null Render/Texture + 空房休眠）**，彻底摆脱 GPU 租金溢价，将单机硬件成本压至 ¥40–100/月（约 ¥5–12/活跃房/月）。

---

## 1. 维度一：`Hades2.exe` 依赖与可剥离性分析

### 1.1 二进制画像与 PE 节结构

| 项目 | `Ship\Hades2.exe`（玩家默认运行） | `Release\Hades2.exe`（开发/Profile 构建） |
| :--- | :--- | :--- |
| 文件大小 | `6,432,432 B`（6.13 MB） | `7,721,032 B`（7.36 MB，开发/Profile 副本，运行时不需要） |
| 架构 / 入口点 | x64，`AddressOfEntryPoint = 0x6654310`（落于 `.bind` 节） | 同为 x64，同样含 `.bind` 节 |
| 真实 OEP（PDB） | `mainCRTStartup` @ `RVA=0x390B50` | 同源 |
| `.text` | `VA=0x1000`, `VSize=3,838,907 B`, `Entropy=6.537`（**未加密**） | 未加密 |
| `.rdata` | `VA=0x3AB000`, `VSize=1,656,452 B`, `Entropy=5.966` | — |
| `.data` | `VA=0x540000`, `VSize=101,242,044 B`（Raw `154 KB`，约 96 MB BSS 静态区） | — |
| `.bind` | `VA=0x6654000`, `RawSize=234,056 B`, **`Entropy=7.959`**（SteamStub v3.1） | 同含 `.bind` |
| PDB 符号 | `Ship\Hades2.pdb`（35.5 MB，18,787 个公开符号，Hell2Modding 运行时直接解析） | — |

> **关键发现**：`.data` 节在进程加载即保留约 **96 MB** 未初始化静态池（`.bss`），且 `Ship\Hades2.pdb` 随零售版完整分发，这也是现有 `native/host-input/loader.patch` 能通过 `big::hades2_symbol_to_address` 按符号名安全挂载 C++ Hook 的底层基础。

### 1.2 图形、窗口、输入与音频依赖全量审计

通过解析 `Ship\Hades2.exe` 的直接导入表（IAT）与延迟加载导入表（Delay-Load IAT）：

| 子系统 | 导入 DLL 与数量 | 关键导入函数 / 硬证据 | 无头化可剥离性判断 |
| :--- | :--- | :--- | :--- |
| **图形渲染** | `d3d12.dll` (3)<br>`dxgi.dll` (1)<br>`dxcompiler.dll` (1)<br>`amd_ags_x64.dll` (2)<br>`GFSDK_Aftermath_Lib.x64.dll` (5) | `D3D12CreateDevice` (`ORD#101`)、`D3D12SerializeVersionedRootSignature`、`CreateDXGIFactory2`、`DxcCreateInstance`。**IAT/延迟导入/字符串中完全不存在 `d3d11.dll`、`vulkan-1.dll`、`opengl32.dll`**（仅有 The-Forge 诊断残留字符串 `SOFTWARE\Khronos\Vulkan\Drivers`）。着色器全在 `Content\Shaders\D3D12\{bin,src}`（96 文件，0.27 MB）。 | **100% 纯 D3D12（The-Forge 引擎）**。无官方软渲染/OpenGL/Vulkan 切换参数；必须保留 D3D12 设备（硬件或 WARP/vkd3d-proton）或在 C++ 层接管渲染器初始化与命令提交。 |
| **窗口与消息循环** | `USER32.dll` (52)<br>`GDI32.dll` | `RegisterClassW`、`CreateWindowExW`、`ShowWindow`、`SetWindowPos`、`PeekMessageA`、`DispatchMessageA`、`EnumDisplayMonitors`、`MessageBoxA/W`。单实例锁：`InitWindow`（`RVA=0x3028C0`）在 `0x3028F5` 调用 `CreateMutexA(NULL, FALSE, "Local\\sg_Hades II")`，冲突（`0xB7`）弹框并退出 `-1`。最小分辨率常量 `sgg::Resolution::MIN_WIDTH = 1024`（`0x4BF3CC`）、`MIN_HEIGHT = 720`（`0x4BF3E0`）。 | **纯 Win32 窗口**。Windows 下可用无焦点隐藏/极小窗口（须解禁最小化停帧），Linux 下需 `Xvfb` 提供虚拟 X11 Display；多实例需 Hook `CreateMutexA`（替代当前 [`tools/dual/mutex.ps1`](../../tools/dual/mutex.ps1) 的外部句柄关闭）。 |
| **输入与手柄** | `SDL2.dll` (36) | 全部 36 个导出均为 `SDL_GameController*` / `SDL_Joystick*` / `SDL_Haptic*` / `SDL_SetHint`，**无任何 `SDL_CreateWindow` 或视频子系统调用**。 | 权威端 0 本地玩家席，手柄完全不需要；可搭配 `/Rumble=false /UseMouse=false`。 |
| **音频引擎** | `fmod.dll` (27)<br>`fmodstudio.dll` (47) | 100% FMOD Studio，**零 XAudio2 / DirectSound 导入**。 | **引擎已内置三层无声/无声卡原生容错**（见 §1.3），无需自写音频桩。 |
| **视频解码** | `bink2w64.dll` | `BinkSetIOSize`、`BinkGetError` 等，`sgg::Bink::OpenMovie`（`RVA=0x196DC0`）与 `Movie::Load`（`RVA=0x198910`）。 | 原生支持 `/DisableBinks=true`，且缺 `.bik` 时记录 `"Missing Bink: %s"` 不崩溃。 |
| **3D 骨骼动画** | `granny2_x64.dll` (54) | 读取 `Content\GR2`（242.63 MB，144 `.gpk` + 145 `.sdb`）。 | **不可直接删除**：见 §2.3 动画时钟与战斗 AI 耦合分析。 |
| **平台 SDK** | `steam_api64.dll` (8, Delay-Load)<br>`EOSSDK-Win64-Shipping.dll` (48, Delay-Load) | 仅 8 个 Steam 客户端 API，**无任何 `SteamGameServer_*`**。`IrisMainApp::Update`（`0x304FCC`）通过 `mPlatformStore`（`0=Steam, 1=Epic`）分流。 | `sgg::SteamWrapper::Initialize`（`0x308720`）失败仅打日志返回 `false`；真正强依赖 Steam 的是 `.bind` 壳（见 §3）。 |

### 1.3 FMOD 音频三级原生容错与 `/DisableAudio=true` 的隐藏脚本陷阱

反汇编 `sgg::AudioManager::Initialize`（`RVA=0x6C970`）、`FModStartup`（`RVA=0x6CC30`）、`LoadBank`（`RVA=0x6D690`）与 `sgg::ScriptAction::PlaySpeech`（`RVA=0x215870`）证实：

1. **第一级（CLI 硬关）**：`AudioManager::Initialize` 在 `0x6C9AB` 检查 `ConfigOptions::DisableAudio`。若为 `true`，直接将 `AudioManager::mState = 0` 并立即返回——**完全跳过 `FModStartup`、WASAPI 设备枚举、音频线程与全部 2.30 GB `.bank`/`.fsb` 加载**。
2. **第二级（无声卡自动退化）**：即便不传 `/DisableAudio=true`，若云服务器无声卡导致 `FMOD::Studio::System::initialize` 失败，`FModStartup` 在 **`RVA=0x6D1A1..0x6D1AD`** 自动重建系统并调用 `mFmodCoreSystemPtr->setOutput(FMOD_OUTPUTTYPE_NOSOUND)`（`edx = 2`），以纯软件空输出继续运行。
3. **第三级（缺 Bank 安全降级）**：若 `Content\Audio\Desktop` 无 `.bank` 文件（`RVA=0x6D326`），日志输出 `"No audio banks loaded, disabling audio"`，干净释放 FMOD 并置 `mState = 0`；后续 `LoadBank` 见 `mState == 0` 直接跳过。

> [!WARNING]
> **实测发现的隐藏脚本副作用（必须处理）**：反汇编 `sgg::ScriptAction::PlaySpeech`（`RVA=0x215870`）在 `0x215BC2..0x215BD8` 处仅当 `AudioManager::mState == 3 || mState == 4` 时才调用 `Play3D`/`Play2D`；当 `/DisableAudio=true`（`mState == 0`）时，**`PlaySpeech` 直接返回 `playedSpeechId = 0`**。  
> 对照零售脚本 `Content\Scripts\AudioLogic.lua:840-905`：
> - **好消息**：因为 `if playedSpeechId > 0 then ... waitUntil(line.Cue) ... end`，`/DisableAudio=true` **绝对不会卡死在 `waitUntil(line.Cue)`**。
> - **坏消息**：返回 `0` 会连带跳过该 `if` 分支内的 `GameState.SpeechRecord[line.Cue]` 计数（L862-864）、`OnLinePlayedSomething`（L875）、`line.PlayedThreadedFunctionName`（L876）、`line.PostLineEvents`（L891）与 `line.PostLineFunctionName`（L895）！
> - **工程对策（二选一）**：
>   - **保守零补丁模式**（不删 `Content\Audio`）：不传 `/DisableAudio=true`，让无声卡云服务器自动走 FMOD `FMOD_OUTPUTTYPE_NOSOUND`（`0x6D1A1`）+ 既有 `authlean` 全局吞掉 `PlaySound`，此时 `VOCallback`（`0x732A0`）照常驱动 `PlaySpeech` 完整生命周期且零声卡依赖。
>   - **极致瘦身模式**（传 `/DisableAudio=true` 并删掉 2.30 GB `Content\Audio`）：在 H2T 权威 Lua 层给 `PlaySpeech` 加约 30 行合成桩（当 `DisableAudio=true` 返回非零合成 `speechId` 并经一帧回调触发 `notifyExistingWaiters(line.Cue)`），即可同时拿到 2.30 GB 磁盘/内存收益与 100% 原版 `PostLineFunctionName`/`SpeechRecord` 语义等价。

### 1.4 隐藏命令行参数全量梳理

`StartApp`（`RVA=0x2FF650`）使用 `OptionSet` 解析启动参数，支持两套入口：

#### A. `StartApp` 显式注册参数（12 个 `AddOption` + 3 个 `AddAltOption`）

| 参数名 | 形式 / 别名 | 源码语义（反汇编核实） | 权威端用途 |
| :--- | :--- | :--- | :--- |
| `/c=<dir>` | `c\|content=` | 覆盖 `Content` 资源根目录 | **极有用**：多实例共享只读裁剪版 Content 目录 |
| `/alternateloglocation=true` | — | 在 `Log::Init` 之前解析，改写日志输出位置 | 多开日志隔离 |
| `/skipzpass` | 布尔开关 | 置 `sgg::RenderCommands::DO_Z_PASS = false`（`0x54897A`） | **极有用**：跳过整趟 Z-Prepass 降低渲染负载 |
| `/strictpackagechecks=false` | 布尔值 | 控制包完整性严格校验 | 裁剪 `.pkg` 探针必备 |
| `/l=<lang>` | `l\|lang=` | 覆盖语言（如 `en`） | 统一权威文本环境 |
| `/windowed` | Alt → `!FullScreen` | 强制窗口模式 | 必开 |
| `/log=<path>` | Alt → `DebugLog` | 指定调试日志路径 | 容器 stdout/文件采集 |
| `/reset` | — | 重置用户配置 | 排障 |
| `/waitfordebugger` | — | 启动挂起等待调试器 | C++ Hook 调试 |
| `/recordassets` | — | 记录资产加载清单 | **极有用**：M5.1 实测运行时最小依赖包清单 |
| `/steampowered` | — | 标记 Steam 启动来源 | 参考 |
| `/epiclocale=` / `/epicuserid=` / `/AUTH_PASSWORD=` / `/epicusername=` | Alt → `UserName` | Epic Games Store 启动参数 | 见 §3.3 平台对比 |

#### B. `OptionSet::ParseConfigOptions`（`RVA=0xFBD50`）通用 `/<ConfigOption>=<value>` 入口

引擎通过 `sgg::registerField<T>` 注册了 **826 个去重 `sgg::ConfigOptions::*` 字段**（1,289 个含构造/析构的 PDB 符号），全部可直接通过命令行 `/<Name>=<Value>` 覆盖。下表列出与无头权威高度相关的核心开关（类型、二进制默认值与初始化函数 `initRVA` 均已从动态初始化器反汇编精确提取）：

| 命令行开关 | 类型 | 默认值 | `initRVA` | 权威推荐值 | 作用与收益 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `/DisableAudio` | `bool` | `false` | `0x2680` | `true`（配 Lua 语音桩）或 `false`（NOSOUND） | 彻底跳过 FMOD 初始化与 2.30 GB 音频加载 |
| `/AllowPlaySpeech` | `bool` | `true` | `0x26C0` | `true` | 保持语音元数据/Lua 流程入口 |
| `/DisableBinks` | `bool` | `false` | `0x4C10` | `true` | 禁用所有 Bink 过场视频，可删 2.66 GB `Content\Movies` |
| `/UseLowResAssets` | `bool` | `false` | `0x5080` | `true` | 强制加载 `720p` 资源包（相比 `1080p` 省一半以上纹理体积与显存） |
| `/AutoDetectLowResAssets` | `bool` | `true` | `0x5040` | `false` | 配合 `/UseLowResAssets=true` 锁定低分辨率包 |
| `/DisableRenderThread` | `bool` | `false` | `0x5310` | 视模式测（Null Render 时 `true`） | 取消独立渲染线程，合并至主线程（降低线程数与同步开销） |
| `/MaxWorkerThreads` | `int` | `6` | `0x5350` | `2` | **多租户关键**：防止单机开 10 房时爆出 60+ 引擎工作线程 |
| `/RequireFocusToUpdate` | `bool` | `true` | `0x2E00` | `false` | 后台失焦继续模拟（`dual`/`trio` 已验证） |
| `/FullScreen` | `bool` | `false` | `0x2F40` | `false` | 禁止独占全屏 |
| `/NoBorder` | `bool` | `false` | `0x2F80` | `true` | 无边框窗口 |
| `/VSync` | `bool` | `true` | `0x2FC0` | `false` | 解除刷新率绑定（WARP/Xvfb 无真显示器刷新） |
| `/FpsLimit` | `string` | `"360"` | `0x3000` | `"60"` | 限帧（合法枚举 `"60"/"90"/"120"/"144"/"165"/"240"/"360"`） |
| `/FastDeviceCreation` | `bool` | `true` | `0x4C50` | `true` | 走 `AddDeviceFast`（`0x1F500`）；`false` 走 `AddDevice`（`0x20100`） |
| `/GraphicsAdapter` | `string` | `"AUTO"` | `0x3100` | `"AUTO"` | 指定适配器名称子串（不能绕过 `DXGI_ADAPTER_FLAG_SOFTWARE` 过滤） |
| `/MSAA` | `bool` | `true` | `0x4BD0` | `false` | 关闭多重采样抗锯齿，减少 RenderTarget 显存 |
| `/DrawBloom` / `/DrawBlur` / `/DrawLights` / `/DrawGround` / `/DrawColorGrading` / `/DrawHealthFX` / `/LightAndShadowEffect` | `bool` | `true` | `0x4C90`–`0x52D0` | 全部 `false` | 关停后处理、光照、泛光、色彩分级与地面绘制通道 |
| `/EnableVfx` / `/ShowUIAnimations` | `bool` | `true` | `0x5150` / `0x3700` | `false` | 禁用引擎级粒子与 UI 动画 |
| `/VfxFrameCap` / `/PermanentVfxCap` / `/SecondaryEffectsFrameCap` / `/SfxFrameCap` / `/Max3DShadows` | `int` | `100` / `150` / `50` / `16` / `10` | `0x51E0` 等 | 全部 `0` | 压零各类特效与 3D 阴影上限 |
| `/AllowSaveLoad` / `/EnableCloudSaves` | `bool` | `true` | `0x5D90` / `0x9080` | `false` | 禁止触碰玩家原版存档与云存档，完全由 D083 `h2t_save` 接管 |
| `/UseAnalytics` / `/CheckForCrashReports` | `bool` | `true` | `0x2EC0` / `0x9180` | `false` | 禁用外联遥测与 Crashpad 上传 |
| `/AssetErrorAsserts` / `/ShowSaveErrors` / `/ShowLogFileError` | `bool` | `true` | `0x55E0`–`0x5860` | `false` | 防止云服务器无头环境下弹出模态断言框阻塞进程 |
| `/FixedStep` | `bool` | `false` | `0x7E00` | 待压测 | `App::UpdateAndDraw`（`0x62CD0`）固定步长模式 |
| `/LoadingSkipRenderFrames` | `int` | `0` | `0x8030` | 待压测 | 加载期跳过渲染帧计数 |
| `/DirectLoad` / `/DirectLoadShell` / `/DirectLoadSave` | `string`/`bool`/`string` | `"F_Opening01"` / `true` / `""` | `0x7190`–`0x7250` | 保持默认（由 H2T 接管启动） | 直入地图调试项 |
| `/AudioMemoryPoolSize` / `/AudioMemoryPoolVoiceSize` | `int` | `115` / `500` | `0x28C0` / `0x2910` | `0`（Hell2Modding `main.cpp:78` 已将 VoiceSize 置 0） | 压缩音频内存池 |

> **明确辟谣（已通过全量 PDB 与字符串扫描证实不存在的伪参数）**：`/Headless`、`/NoGraphics`、`/NullRender`、`/UseVulkan`、`/UseDirectX`、`/UseWARP`、`/NoSteam`、`/NoSound`、`/SkipIntro`、`/DisplayWidth` 均**不存在**于 `Hades2.exe`。

### 1.5 磁盘体积拆解（11.23 GB）与云端镜像三级裁剪方案

实测安装目录总大小 **11,228.75 MB（11.23 GB）**：`Content/` `11,050.34 MB`（5,805 文件）+ `Ship/` `87.20 MB`（41 文件，含 `Hades2.pdb` 35.5 MB）+ `Release/` `91.21 MB`（42 文件，运行无需）。

| `Content/` 子目录 | 体积 (MB) | 占比 | 文件构成 | 权威逻辑必需性 | 裁剪策略与注意事项 |
| :--- | ---: | ---: | :--- | :--- | :--- |
| `Packages` | **5,475.81** | 49.6% | 180 `.pkg` (5,424.8 MB，分 `1080p/` + `720p/` 双套) + 170 `.pkg_manifest` (**50.98 MB**) | **Manifest 必需**；像素数据可剥离 | ① 零补丁：配 `/UseLowResAssets=true` 删 `1080p/` 省 ~3.5 GB。<br>② C++ Hook `ReadTexture2D`（`0x1A4F20`）：保留 `.pkg_manifest`（51 MB），删全部 `.pkg` 省 **5.42 GB**！*注意*：反汇编 `LoadPackage`（`0x1A34E0`）证实若直接删 `.pkg` 而不改 C++，在 `0x1A381A` 会提前跳出从而连带跳过 `LoadManifest`（`0x1A3842`）。 |
| `Movies` | **2,663.41** | 24.1% | 341 `.bik` + 341 `.bik_atlas` | **否** | 配 `/DisableBinks=true` 整目录可删（省 2.66 GB）。 |
| `Audio` | **2,302.72** | 20.8% | 82 `.fsb` (1,153 MB) + 45 `.bank` (1,148 MB，含 `Music.bank` 802 MB) | 仅语音时长/事件回调（见 §1.3） | 配 `/DisableAudio=true` + H2T 合成 `PlaySpeech` 桩整目录可删（省 2.30 GB）。 |
| `GR2` | **242.63** | 2.2% | 144 `.gpk` + 145 `.sdb`（Granny3D 骨骼动画） | **必须保留** | 战斗 AI 通过 `NotifyOnAnimationTimeRemaining` 依赖 3D 角色动画时长（§2.3）。 |
| `Fonts` | **146.32** | 1.3% | 49 `.xnb` + 4 `.otf` + 3 `.ttf` | 启动基础字体 | 仅保留默认英语字体或全留（146 MB 可接受）。 |
| `Game` | **117.86** | 1.1% | 3,032 `.sjson`（单位/武器/房间/动画定义） | **强必需** | 完整保留。 |
| `Maps` | **80.77** | 0.7% | 311 `.thing_bin` + 287 `.map_text`（碰撞/导航/地图） | **强必需** | 完整保留。 |
| `Scripts` | **20.53** | 0.2% | 479 `.lua`（全部游戏规则） | **强必需** | 完整保留。 |
| `Shaders` | **0.27** | <0.1% | 96 D3D12 着色器 | 初始化必需（Null Render 下可极小保留） | 仅 0.27 MB，完整保留。 |

**裁剪收益汇总**：
- **L0 原版全量**：`11.23 GB`
- **L1 零 C++ 补丁安全裁剪**（删 `Release/`、`Movies/`、`Audio/`、`Packages/1080p/`，配 `/DisableAudio=true /DisableBinks=true /UseLowResAssets=true`）：**`~2.5 GB`**（压缩比 **78%**）
- **L2 叠 C++ Null-Texture 裁剪**（再删全部 `.pkg`，仅留 51 MB `.pkg_manifest` + `GR2` + `Game` + `Maps` + `Scripts` + `Fonts` + `Ship`）：**`~0.68 GB`**（压缩比 **94%**，极其适合云服务器多容器 OverlayFS 共享只读基底）

---

## 2. 维度二：无卡软件渲染与真无头改造可行性

### 2.1 路径 A：Windows 无 GPU 服务器 + Microsoft WARP 软件渲染

Windows 10/11 及 Windows Server 2019/2022/2025 内置 **Microsoft Basic Render Driver（WARP）**，支持 **D3D12 Feature Level 12_1、Shader Model 6.x 与 Wave Intrinsics（WaveOps）**，完全满足 `initRenderer`（`RVA=0x213B0`）的硬件特性校验：
- `IsAdapterCompatible`（`RVA=0x1F270`）：要求 `D3D_FEATURE_LEVEL_12_0`（`0xC000`）且不在黑名单 `IsBlacklisted`（`0x1F1F0`）。
- `initRenderer`（`RVA=0x213B0`）：校验 `Shader Model 6.0`（`0x60`）与 `WaveOps`（`"SM_6_0 is supported on the GPU but wave intresics isn't"`），并拒绝 `gpu.cfg` 中的 `Office Preset`（`0x217B2: cmp dword ptr [rax+19Ch], 2`；零售安装目录不含 `gpu.cfg`，默认不触发）。

**为什么原版 `Hades2.exe` 在无卡 Windows 上直接闪退？**  
反汇编抓出 **全部 3 处硬编码 `DXGI_ADAPTER_FLAG_SOFTWARE`（`0x2`）拦截点**：
1. `getAvailableAdapters`（`RVA=0x1F320`）→ **`RVA=0x1F3D6`**：`test byte ptr [rsp+180h], 2; jne skip`
2. `AddDeviceFast`（`RVA=0x1F500`，默认 `/FastDeviceCreation=true` 路径）→ **`RVA=0x1F707`**：`test byte ptr [rbp+5B0h], 2; jne 0x1F807`
3. `AddDevice`（`RVA=0x20100`，`/FastDeviceCreation=false` 回退路径）→ **`RVA=0x202D8`**：`test byte ptr [rbp+520h], 2; jne 0x20529`，循环结束无硬件卡时于 **`RVA=0x20439`** 打印 `"The only available GPU with compatible feature level found was a software adapter. Early exiting"` 并早退。

**解锁方案与性能瓶颈**：
- **解锁**：仅需约 **20 行 C++ Hook**（拦截 `IDXGIAdapter1::GetDesc1` 清零 `pDesc->Flags &= ~DXGI_ADAPTER_FLAG_SOFTWARE`；或在 `dxgi.dll`/`Hell2Modding` 中放行 WARP 的 `VendorId=0x1414, DeviceId=0x8C`）即可让 `initRenderer` 与 `D3D12CreateDevice` 顺利在 WARP 上跑通。
- **瓶颈**：如果**只解锁 WARP 而不跳过绘制命令**，WARP 会在 CPU 上真实执行全部 2D/3D/粒子光栅化与 ~1.4 GB 纹理上传（占大量系统内存与 2–4 个满载 CPU 核，战斗帧率易跌破 20–30 FPS 拖慢 `world/wall`）。**因此 WARP 必须配合 §2.3 的 C++ Null Render/Texture Hook 一起使用**，此时 WARP 只作为“空壳合规 D3D12 设备”提供初始化上下文与同步原语，CPU 光栅化开销归零。

### 2.2 路径 B：Linux 无 GPU 服务器（Wine/Proton + Xvfb + vkd3d-proton + Mesa Lavapipe）

Linux 无卡云主机（如 Hetzner / 阿里云 / 腾讯云 4–8 vCPU Linux 实例）月租比同配 Windows 服务器低 30%–50%，且容器化编排体验远胜 Windows。完整无卡执行栈如下：

```text
Hades2.exe (x64 Win32, D3D12 + Win32 USER32 + FMOD + Winsock2)
  ├─ Hell2Modding-Win64.dll (d3d12.dll 代理注入，需 WINEDLLOVERRIDES="d3d12=n,b")
  │    └─ H2T native/ C++ 补丁 (Null Render + Null Texture + App::Update 泵 + Mutex/SavedGames 隔离)
  ├─ vkd3d-proton (将 D3D12 + DXIL SM6.0 翻译为 Vulkan SPIR-V + Subgroup/WaveOps)
  ├─ Mesa Lavapipe (LLVM CPU Vulkan 软实现，LLVM 15+ 支持 Vulkan 1.3 + Subgroup)
  └─ Wine / Proton (GE-Proton / Wine 9+) + Xvfb (:99 虚拟 1280×720 X11 显示) + 无声卡 (FMOD NOSOUND / DisableAudio)
```

**逐项兼容性与实务风险核查**：
1. **DLL 代理注入**：Hell2Modding 依赖 `Ship\d3d12.dll` 代理加载，Linux Wine 下必须设置 `WINEDLLOVERRIDES="d3d12=n,b"` 并在代理内部把真实 D3D12 转发给 vkd3d-proton 提供的系统 `d3d12.dll`（Steam Deck / Proton 运行 Hades II + Hell2Modding 社区已有成熟先例）。
2. **Lavapipe 软件设备标志**：Mesa Lavapipe 报告 `VK_PHYSICAL_DEVICE_TYPE_CPU`，vkd3d-proton 在较新版本中可能向 DXGI 暴露 `DXGI_ADAPTER_FLAG_SOFTWARE` 或被 `IsBlacklisted` 过滤；加上 §2.1 同款 `GetDesc1` 掩码 Hook 即可双平台（Windows WARP & Linux Lavapipe）统一免疫。
3. **文件重定向与网络栈**：
   - 现有 [`native/host-input/known-folder-redirect.hpp`](../../native/host-input/known-folder-redirect.hpp) Hook `shell32.dll!SHGetKnownFolderPath` 读取 `H2T_SAVED_GAMES_DIR`——Wine 完整实现了 `SHGetKnownFolderPath`，可无缝在单容器/多进程中隔离各房目录。
   - H2T 网络层使用 LuaSocket + Winsock2 TCP（见 [`docs/network.md`](../network.md)），Wine 的 `ws2_32` 直接映射 Linux POSIX socket，延迟与原生几乎一致（< 0.2 ms 额外开销）。
4. **最大瓶颈**：同样不能让 Lavapipe 真正光栅化 1080p 画面（实测类 2D/3D D3D12 游戏在 Lavapipe 全渲下仅 5–15 FPS 且吃满 4–8 核）；**必须叠加 §2.3 的 C++ Null Render/Texture 补丁**，把 Lavapipe 退化为“仅在启动期响应 D3D12 设备/管线对象创建、运行期零 DrawCall”的极薄兼容层。
5. **SteamStub 约束**：Linux 下依然受 §3 的 `.bind` SteamStub 约束（见 §3.2/§3.3 讨论 Steam 客户端 headless 启动与 Epic 零售版差异）。

### 2.3 路径 C：C++ Detour 级「真无头 Null Render / Null Texture」与四大耦合红线

本仓库已有现成的 C++ 原生补丁工程（[`native/host-input/loader.patch`](../../native/host-input/loader.patch) 基于 Hell2Modding 的 `big::hades2_symbol_to_address`、`big::hooking::detour_hook_helper` 与 `SafetyHookMid`，直接读取零售 `Hades2.pdb` 符号表）。这使我们在 C++ 层做「精准外科学手术」的成本极低，但**反汇编揭示了 4 条绝对不能踩的渲染-逻辑耦合红线**：

#### 四大耦合红线（反汇编 + 源码铁证）

1. **红线 1：`WindowsMain`（`RVA=0x1B600`）最小化直接跳过整个模拟更新**
   - 反汇编 `0x1B999..0x1B9D0`：主循环每帧读取 `gWindowDesc->minimized`（`[141767748h]+0x40`），一旦非零则执行 **`Sleep(1)` 并同时跳过 `IApp::Update(dt)`（`[rax+20h]`）与 `IApp::Draw()`（`[rax+28h]`）**！
   - 这从二进制层面彻底解释了 [`docs/research/authlean.md`](authlean.md) §1.1 实测 `SW_MINIMIZE` 导致 `fps=0, tickHz=0, world/wall=0` 的根因。
2. **红线 2：`EntityCommandBuffer::RunCommands` 寄生在 `sgg::App::Draw`（`RVA=0x63EE5..0x63F0C`）中**
   - `App::UpdateAndDraw`（`RVA=0x62CD0`）在步进物理/Lua 之后，于 `App::Draw` 内部刷新两个 `EntityManager` 的延迟实体命令缓冲（`EntityCommandBuffer::RunCommands`），随后才推进 `RenderCommands::WRITE` 计数。
   - **推论**：绝对不能把整个 `App::Draw` 直接 `return` 跳过，否则延迟创建/销毁的玩法实体会堆积失同步。
3. **红线 3：`Hell2Modding` 将 H2T 权威主循环挂载在 `IDXGISwapChain::Present` 上**
   - [`src/reload.lua:472`](../../src/reload.lua#L472) 通过 `rom.gui.add_always_draw_imgui(frame)` 注册 H2T 的 `Menu.pump`、`stepServer`（20 Hz 网络泵）与 `authWeb`。Hell2Modding 在其 Hook 的 `IDXGISwapChain::Present`（原版调用点在 `sgg::ForgeRenderer::CmdRecord_EndFrame` `RVA=0x1F9FE4`，受 `sgg::gPresent` `RVA=0x831F5C` 门控）里触发 ImGui 回调。
   - **推论**：一旦跳过 `Present` 或彻底断掉交换链提交，H2T 网络泵就会饿死；**必须先将 H2T 权威 `frame()` 泵从 `add_always_draw_imgui` 迁至 `sgg::App::Update`（`RVA=0x63110`）或 `sgg::IrisMainApp::Update`（`RVA=0x304EB0`）**。
4. **红线 4：动画时钟与屏幕逻辑常量是玩法逻辑的一部分**
   - **战斗 AI 强依赖动画剩余时间**：静态扫描零售 `Content\Scripts\*.lua` 证实，`NotifyOnAnimationTimeRemaining` 在 **8 个文件共 13 处**被直接调用，其中 4 处就在核心战斗脚本 `EnemyAILogic.lua:2332, 3764, 3838, 3854`（`PreAttackWaitForAnimation` / 攻击前摇与收招时序），另有 `EncounterLogic.lua:2261`（柱子重生）、`GhostAdminPresentation.lua:249`（三界釜）与 `PresentationBiomeF.lua:27, 243`（赫卡忒 Boss 战）。因此**必须保留 2D/Granny3D 动画时间推进器与 `Content\GR2\`（243 MB）**，不可粗暴掐断 `SetAnimation` 或动画 Update。
   - **屏幕逻辑坐标系**：`ScreenCenterX`（65 文件 280 处）、`ScreenCenterY`（64 文件 227 处）、`ScreenScaleX/Y`（40/23 文件）由 `RunLogic.lua:2509` 基于逻辑视口宽高初始化；窗口可隐藏或虚拟化，但必须向引擎汇报稳定的虚拟逻辑分辨率（如 `1280×720` 或 `1920×1080`，不低于 `MIN_WIDTH=1024, MIN_HEIGHT=720`）。

#### 精准 6 点 C++ 无头手术方案（约 150–300 行 C++，零破坏上述红线）

结合既有 D104b Lua 层瘦身（[`src/gameplay/presentation_effects.lua`](../../src/gameplay/presentation_effects.lua) 已全局吞掉 42 个纯视听引擎原语 + 3 个根 `WaitEvent` + [`src/hack/auth_sink.lua`](../../src/hack/auth_sink.lua) 26 个 `UI_SCREEN_SINKS`，已消除了绝大多数脚本层 UI 构造开销），C++ 层仅需补齐以下 6 个精准 Hook：

| 序号 | Hook 目标（精确符号 / RVA） | 改动策略 | 预期收益 |
| :---: | :--- | :--- | :--- |
| **H1** | `IDXGIAdapter1::GetDesc1`（拦截 `0x1F3D6` / `0x1F707` / `0x202D8` 读取的 `Flags`） | 清零 `DXGI_ADAPTER_FLAG_SOFTWARE`（`0x2`），允许 WARP / Lavapipe 通过适配器筛选 | **解锁无 GPU 运行**（Windows & Linux 通用） |
| **H2** | `WindowsMain`（`0x1B9A0`）或 `WinProc`（`0x19AC4`） | 永不置位 `gWindowDesc->minimized`（`+0x40`），或跳过 `0x1B9A0` 分支 | 允许最小化/彻底隐藏窗口（`SW_HIDE`）且逻辑满速推进 |
| **H3** | `sgg::IrisMainApp::Update`（`0x304EB0`）或 `sgg::App::Update`（`0x63110`） | 暴露原生回调给 H2T Lua 驱动 `frame()`（取代 `add_always_draw_imgui` 强依赖 `Present`） | **解耦 H2T 网络泵与图形 `Present`**，并使 `dt` 步进稳定（主循环 `0x1B94C..0x1B981` 自带 `dt > 0.15s -> 0.05s` 防爆与 `App::UpdateAndDraw` `<= 0.125s` 累加器） |
| **H4** | `sgg::RenderCommands::Run`（`RVA=0x1FE4C0`）+ `sgg::ForgeRenderer::CmdRecord_EndFrame`（`0x1F9EB0`） | 在**保留 `App::Draw` 内 `EntityCommandBuffer::RunCommands`（`0x63EE5`）正常执行**的前提下，将 `RenderCommands::Run` 替换为“仅消费命令环（令 `READ = WRITE` 并释放延迟析构队列）+ 跳过全部 D3D12 `DrawIndexed`/`queueSubmit`/`Present`”，同时辅以 `/FpsLimit=60` 或 `Sleep` 控帧 | **GPU DrawCall 归零、WARP/Lavapipe 软光栅 CPU 占用归零**，并保留 `EntityCommandBuffer` 100% 完整语义 |
| **H5** | `sgg::GameAssetManager::LoadPackage`（`0x1A34E0`）+ `ReadTexture2D`（`0x1A4F20`） | 始终执行 `LoadManifest`（`0x1A3842`）保持图集名与尺寸查询正常，但在 `ReadTexture2D` 中跳过 `.pkg` 像素解压与 D3D12MA 上传，统一绑定单一共享 1×1 占位纹理 | **显存从 `authlean.md` 实测的 1,418–1,579 MB 骤降至 ~30–80 MB**（降幅 >95%），并释放 **5.42 GB** 磁盘 `.pkg` |
| **H6** | `kernel32.dll!CreateMutexA`（命中 `InitWindow` `0x3028F5` 的 `"Local\\sg_Hades II"`） | 按环境变量 `H2T_INSTANCE_ID` 改写互斥锁名（如 `"Local\\sg_Hades II_<id>"`），与现有 `H2T_SAVED_GAMES_DIR` 配套 | **无竞态并发多开**（替代 [`tools/dual/mutex.ps1`](../../tools/dual/mutex.ps1) 的串行外部关句柄方案，Linux Wine 下同样生效） |

> **关键量化对比（对照 [`docs/research/authlean.md`](authlean.md) §1 实测数据）**：  
> 仅靠窗口 `SW_HIDE` 或缩至 `178×64` 时，战斗房显存恒定为 **1,418.6 MB**（片尾 **1,578.8 MB**），内存 **1,233–1,609 MB**，CPU **2.6%–3.7%**（单核约 25%–35%）。加上 **H4 + H5** 后，预计单房常驻可压至 **VRAM < 80 MB（软渲走系统内存）、RAM ~450–700 MB、单核 CPU ~15%–25%**（具体待 M5.2 实测验收）。

---

## 3. 维度三：Steam DRM、云端无头启动与合规边界

### 3.1 硬证据：SteamStub v3.1（`.bind` 节）才是无 Steam 退出的真因

通过解析 PE 头与 `.bind` 节首部字节：
- `Ship\Hades2.exe` 与 `Release\Hades2.exe` 均包含 **`.bind` 节**（`VA=0x6654000`，`RawSize=234,056 B`，`Entropy=7.959`）。
- PE `AddressOfEntryPoint = 0x6654310`（位于 `.bind + 0x310`，呈现标准 Valve SteamStub v3.1 `e8 00 00 00 00 50 53 ...` 入口与 XOR 加密头；而 `.text` 节熵值仅 `6.537`，说明代码节**未加密**，`.bind` 仅作为进入 `mainCRTStartup` `0x390B50` 之前的 Steam 客户端 IPC 校验壳）。
- **结论纠偏**：此前 `dual` 调试中观察到的“未启动 Steam 运行 `Hades2.exe` 立即退出（exit code **53**）并拉起 `steam://run/1145350//...`”**完全由 `.bind` SteamStub 壳在 `main` 之前触发**，而非游戏逻辑层的 `steam_api64.dll`。
- 对照反汇编 `sgg::SteamWrapper::Initialize`（`RVA=0x308720`）：游戏本体仅延迟导入 8 个 `steam_api64.dll` 函数；当 `SteamAPI_Init` 失败时，引擎**只打印 `"SteamAPI failed to initialize: %s"` 并返回 `false`，完全不会退出游戏**。

### 3.2 `ISteamGameServer` 与 SteamCMD 匿名专用服：不可行

1. 全量 IAT / 延迟导入 / PDB 符号扫描确认：`Hades2.exe` **不包含任何 `SteamGameServer_*` API**，引擎层面没有实现 Steam 专用服务器协议。
2. Steam AppID `1145350`（Hades II）无官方 Dedicated Server 子 AppID，**无法通过 SteamCMD `login anonymous` 匿名下载或无账号启动**。

### 3.3 平台版本差异：Steam vs Epic Games Store vs macOS

| 发行版本 | DRM / 启动器依赖 | 图形 API & 架构 | 无头云服适配评估 |
| :--- | :--- | :--- | :--- |
| **Steam Windows 版** | **含 SteamStub v3.1 `.bind`**（强依赖本地运行且已登录正版账号的 `steam.exe` IPC） | x64 + D3D12 | 云主机上可运行无头 Steam 客户端（Windows/Wine + `Xvfb` + `steam -silent -no-browser`），且**单机单账号可多开多个 `Hades2.exe` 进程**（`dual`/`trio` 已实机证实 `AppID 1145350 adding PID ...`），但**不能跨多台云主机共享同一个 Steam 账号**（会被异地登录踢下线），且 Steam 客户端自身额外占用 ~300–500 MB RAM。 |
| **Epic Games Store Windows 版** | **不含 Valve SteamStub `.bind`**；`Hades2.exe` 已内置 48 个 `EOSSDK-Win64-Shipping.dll` 延迟导入（`mPlatformStore == 1`）与 `/AUTH_PASSWORD=` 参数 | x64 + D3D12（同源引擎，PDB/函数结构待实机比对） | 若 Epic 零售包如大量单机作品一样免在线 DRM（仅在未传 `/AUTH_PASSWORD=` 时跳过 EOS 云存档/成就，像 `SteamWrapper` 一样静默降级），则**在 BYO 自建 Linux/Windows 云服场景下彻底省去常驻启动器开销**。*待 M5.1 购入或验证 Epic 零售包二进制是否无壳与偏移兼容*。 |
| **macOS 版** | Steam Mac 版 | Apple Silicon + Metal 后端 | 既非 x86_64 Windows 也非 D3D12，且无云厂商提供廉价按需 Mac 机器（AWS EC2 Mac 最低 $1.08/h ≈ $780/月），**完全不适合作为云端权威底座**。 |

### 3.4 法律与合规红线（Valve SSA & 著作权）

1. **严禁行为（红线）**：
   - 严禁制作或公开分发包含 `Hades2.exe`、`Content/` 资源或**去壳/破解 `.bind`** 二进制的 Docker 镜像或整合包（违反 DMCA/著作权法及 Valve SSA）。
   - 严禁由项目方或第三方用单个/批量个人 Steam 账号搭建商业化多租户公服对外收租。
2. **安全合规路径**：
   - **路线 A（面向全部公开用户的默认方案）**：采用**方案 4（零租金主机迁移 + 存档漫游）**，每位联机玩家均在自己合法购买的本地游戏客户端上运行，云端只托管几百 KB 的纯 JSON/Lua ValueGraph 存档（`h2tsave.cur`）与房间发现信令，**0 游戏资产上云、0 DRM 碰撞、0 封号风险**。
   - **路线 B（面向亲友团/社区的高级自建选项）**：仅开源发布 **Mod DLL + 启动编排脚本/Dockerfile（BYO 挂载模式）**，由用户自行将自己正版购买的 `Hades II` 目录挂载进自有机器/私有云服务器，并按需登录自己的正版 Steam（单机多房）或 Epic 副本。
   - **联机发现层**：专用服接入无需依赖 `ISteamGameServer`，继续沿用 H2T 既有 TCP 端口 + 控制页房间码（[`docs/network.md`](../network.md)）或 D108 Steam Lobby（用于客户端发现与交换房主端点/NAT 穿透信息）。

---

## 4. 维度四：4 种可落地部署架构的深度量化对比

### 4.1 资源基准与空房休眠模型

基于 [`docs/research/authlean.md`](authlean.md) §1 实机测量（`trio` 3 实例战斗房 `F_Combat01` & 片尾 `EndCredits01`）及 §1–§2 的二进制取证：
- **单活跃房（无 C++ VRAM 补丁，仅 `authlean` + `D_tiny 178×64`）**：VRAM **1,418–1,579 MB**、RAM **1,233–1,609 MB**、CPU **~0.4–0.5 vCPU**（总计 3.3% / 12-16 逻辑核）。
- **单活跃房（叠加 C++ H4 Null Render + H5 Null Texture + `/DisableAudio=true /DisableBinks=true /MaxWorkerThreads=2`）**：预计 VRAM **< 80 MB**（无卡走系统内存）、RAM **~550–800 MB**、CPU **~0.25–0.4 vCPU**（待 M5.2 实机确认）。
- **空房休眠（Idle Sleep / Wake-on-Connect）**：借助 D083 [`src/hack/h2t_save.lua`](../../src/hack/h2t_save.lua)（每个房间的 `GameState` 世界分区 + 全员 `H2TPersonal` 分席分区 + `CurrentRun` 原子写盘为 `h2tsave.cur` / `.prev`，仅 **~100–500 KB**）：
  - 当某房间连续 **5 分钟** 0 在线玩家时，托管网关发指令执行 `H2TSave` 并优雅退出该 `Hades2.exe` 进程，**资源占用立即归零**（仅剩几百 KB 磁盘存档）。
  - 玩家再次输入房间码或经 Lobby 请求接入时，网关按需冷启新进程（配合 H5 跳过 5.4 GB `.pkg` 纹理加载，预计 **3–6 秒**完成冷启并自动恢复 `h2tsave.cur`；未加 H5 时约 **10–15 秒**）。
  - 对亲友固定团而言，日均在线 2–4 小时，**空房休眠可将物理并发复用率再放大 4×–6×**！

### 4.2 四大部署架构全景对比表

> 价格口径：参考 2025–2026 公开云厂商按月/包年常规价位区间（海外 Hetzner/OVH/GCP/AWS，国内阿里云/腾讯云/轻量应用服务器/AutoDL），仅供架构选型量级对比。

| 评估维度 | 方案 1：Linux 无卡云服务器<br>*(Wine/Proton + Lavapipe + C++ Null Render/Tex + 休眠)* | 方案 2：Windows 无卡云服务器<br>*(WARP `GetDesc1` Hook + C++ Null Render/Tex + 休眠)* | 方案 3：单 GPU 云 / 玩家闲置 PC 单机多开<br>*(极小窗口 + `authlean` + 休眠，可选加 Null-Tex)* | 方案 4：零租金可迁移主机 / 存档漫游<br>*(D083 `h2t_save` + D108 Steam Lobby + 轻量对象存储)* |
| :--- | :--- | :--- | :--- | :--- |
| **典型硬件配置** | 4 vCPU / 8 GB RAM / 40 GB SSD（如 Hetzner CX32 / 国内轻量 4C8G） | 4 vCPU / 8 GB RAM Windows Server（如国内 4C8G Win / AWS t3.xlarge） | **3a 云 GPU**：1× L4 24GB / 8C32G（GCP/AWS/AutoDL）<br>**3b 闲置 PC**：1× RTX 3060/5060 8-16GB + 16-32GB RAM | 玩家现有联机电脑 + 免费/极低配中继（Cloudflare R2 / OSS / Git / 1C1G 信令） |
| **月租成本（整机）** | **¥40–100 / 月**（$6–14/月） | **¥120–260 / 月**（$18–38/月，含 Windows 授权溢价） | **3a 云 GPU**：¥1,200–3,500 / 月（按需竞价/AutoDL 约 ¥600–1,200）<br>**3b 闲置家宽 PC**：仅电费 **¥30–60 / 月** | **¥0–15 / 月**（100 个团存档总量 < 50 MB，R2/OSS 免费额度内） |
| **单机承载上限（同时活跃房）** | **6–10 活跃房**（受限于 8 GB RAM 与 4 vCPU；叠加休眠可托管 30–50 固定团） | **5–8 活跃房**（Windows OS + Steam 客户端基础内存更高） | **未加 Null-Tex**：受 VRAM 1.45 GB/房限制，8 GB 卡 **4 房** / 24 GB L4 **13–14 房**<br>**加 Null-Tex**：受 CPU/RAM 限制，8C32G 可达 **16–20 活跃房** | **无单机上限**（算力分散在各团当前房主 PC 上） |
| **折合单活跃房月成本** | **¥5–15 / 房 / 月**（最低云端单房成本） | **¥20–45 / 房 / 月** | **3a 云 GPU**：¥90–250 / 房（加 Null-Tex 后 ¥60–170）<br>**3b 闲置 PC**：¥5–10 / 房 | **¥0 / 房 / 月** |
| **网络延迟体验** | 可选离玩家最近的国内/亚太机房，**RTT 15–40 ms**，无 NAT 穿透失败 | 同左，**RTT 15–40 ms** | 3a 同左；3b 受家宽上行与 NAT 类型影响（RTT 25–80 ms，常需中继/Tailscale/FRP） | 取决于当任房主与队友间直连/Steam SDR 中继，**RTT 20–70 ms** |
| **工程投入（人天）** | **较高（12–18 人天）**：6 处 C++ Hook + Wine/vkd3d-proton/Lavapipe 调试 + Docker BYO 编排 + 休眠网关 | **中等（8–12 人天）**：同套 6 处 C++ Hook（免 Wine/Lavapipe 调试）+ 休眠网关 | **最低（3–5 人天）**：直接复用现有 `trio` 极小窗口 + `authlean` + `H2T_SAVED_GAMES_DIR`，仅补休眠网关与 `CreateMutexA` Hook | **较低（5–8 人天）**：基于现有 D083 `h2t_save` 补齐“夜内 `StartNextMap` 恢复” + D108 Lobby 房主租约交接 + 对象存储同步 |
| **DRM / 合规风险** | **中（仅限 BYO 自建）**：单机需运行 1 个 Steam 客户端（或自备 Epic 版）；禁止分发游戏镜像 | **中（仅限 BYO 自建）**：同左，Windows 上运行原生 Steam 客户端更稳 | **低-中（BYO/亲友自用极稳）**：3b 玩家自家 PC 挂自己正版 Steam 账号多开几乎无风控 | **极低（零合规风险）**：100% 玩家本地正版运行，完全符合 Valve SSA，可安全公开发布 |
| **核心短板** | Wine + vkd3d-proton + Lavapipe 组合随游戏热更新/驱动更新有维护面；仍需解决 Steam/Epic 登录态保活 | Windows 云主机性价比明显不如 Linux；容器化不如 Linux 轻量 | 云 GPU 整机门槛太高（对 1 个 4 人小团不划算）；闲置 PC 依赖房主不开机/不断电 | 无人在线时无常驻进程（非短板，反而省电）；**房主突然断电/强杀时最多回滚到最近一次房门 `RequestSave` 检查点**（`h2t_save` 随原版切房自动落盘） |

### 4.3 架构选型决策结论

1. **为什么不能只押注「官方租无卡云 7×24」作为 Release 5 唯一方案？**  
   即便攻克了 C++ Null Render/Texture，SteamStub `.bind` 与 Valve SSA 决定了**项目方不可能合规地替所有玩家免费或收费托管公共云端权威**。因此面向大众玩家的默认体验必须由 **方案 4（零租金主机迁移 + 存档漫游）** 托底。
2. **为什么「C++ Null Render/Texture（方案 1 / 方案 2 / 方案 3 增强版）」仍然极具价值？**  
   - 对亲友固定团（例如 4 个朋友合租一台 ¥60/月的 4C8G Linux 轻量云，挂载其中一人的正版游戏目录），**方案 1** 是唯一能做到“任何一个人随时上线、不用管谁开着电脑、延迟稳定 20ms、人均 ¥15/月”的终极形态。
   - 即使在 **方案 3b（玩家自己主机后台挂权威）** 中，C++ Null-Texture（H5）把单权威显存从 **1.42 GB 压到 < 80 MB**，让 8 GB 显存笔记本一边挂本地权威一边开本地访客客户端时不再爆显存！
3. **最优组合策略**：
   - **短期立即可用**：优先交付 **方案 4（公开发行默认）** + **方案 3（亲友/闲置主机自建）**；
   - **中期降本突破**：通过 M5.1/M5.2 交付 6 点 C++ 无头补丁，先后打通 **方案 2（Windows WARP）** 与 **方案 1（Linux Wine + Lavapipe）**，把自建常驻服月门槛从 ¥1,200+ GPU 云降至 ¥40–100 无卡云。

---

## 5. 维度五：第 5 版（Release 5）分阶段落地路线图

> **执行原则**：严格遵守本仓库隔离规范（绝不触碰玩家真实 `Saved Games\Hades II`，开发回归全部走 `H2T_SAVED_GAMES_DIR` 隔离目录与离线/独立探针实例）。

### M5.1 最小无头探针与 CLI/WARP 边界实测（预计 1–2 天）

- **目标**：不改业务 Lua，用最小探针验证原版 CLI 裁剪上限、WARP 解锁可行性与 `/DisableAudio=true` 脚本边界。
- **具体任务**：
  1. 在独立隔离目录（配 `H2T_SAVED_GAMES_DIR`）测试原版 CLI 组合：
     ```text
     Hades2.exe /windowed /NoBorder=true /RequireFocusToUpdate=false /AllowSaveLoad=false /EnableCloudSaves=false /UseAnalytics=false /CheckForCrashReports=false /DisableBinks=true /UseLowResAssets=true /skipzpass /VSync=false /FpsLimit=60 /MSAA=false /DrawBloom=false /DrawBlur=false /DrawLights=false /DrawColorGrading=false /DrawHealthFX=false /LightAndShadowEffect=false /EnableVfx=false /Max3DShadows=0 /VfxFrameCap=0 /PermanentVfxCap=0 /MaxWorkerThreads=2 /recordassets
     ```
  2. 分别对照 `/DisableAudio=false`（FMOD NOSOUND）与 `/DisableAudio=true`（实测 `AudioLogic.lua:840` 跳过 `PostLineFunctionName` 的实际影响清单，并确定 30 行 Lua 合成 `PlaySpeech` 桩是否足够）。
  3. 编写 ~20 行独立 `GetDesc1` Hook 探针（清零 `DXGI_ADAPTER_FLAG_SOFTWARE`），在本机禁用硬件适配器或指定 WARP 枚举验证 `Hades2.exe` 能否在 WARP 上完成 `initRenderer` 并进入主城 `Hub_PreRun`。
  4. （可选）核验 Epic Games Store 零售版 `Hades2.exe` 是否无 `.bind` 壳及 PDB/RVA 兼容性。
- **验收标准**：产出 M5.1 实测基准表（冷启耗时、RAM、VRAM、CPU、`/recordassets` 最小包清单），零修改真实存档目录。

### M5.2 C++ 静音+跳渲染+零纹理补丁与双平台基准压测（预计 3–5 天）

- **目标**：在 `native/` 新增 `headless-authority` 模块（经环境变量 `H2T_HEADLESS=1` 显式启用，默认完全关闭不影响普通玩家客户端）。
- **具体任务**：
  1. 实现 §2.3 的全部 6 个 C++ Hook（H1 `GetDesc1` 放行软渲、H2 解除 `WindowsMain` `0x1B9A0` 最小化停帧、H3 `App::Update` 独立驱动 H2T `frame()` 泵、H4 `RenderCommands::Run` 空消费同时保留 `EntityCommandBuffer::RunCommands`、H5 `ReadTexture2D` 1×1 占位纹理、H6 `CreateMutexA` 实例隔离）。
  2. 补齐 `/DisableAudio=true` 下的 `PlaySpeech` Lua 合成桩（维持 `SpeechRecord` 与 `PostLineFunctionName` 等价）。
  3. **双平台压测与等价性回归**：
     - 平台 A：Windows + WARP（关闭硬件 GPU 路径）；
     - 平台 B：Linux 容器（Wine/Proton + `Xvfb` + `vkd3d-proton` + Mesa Lavapipe）。
     - 跑标准战斗房（`F_Combat01` 含 `EnemyAILogic.lua` `NotifyOnAnimationTimeRemaining` 攻击节奏）、三界釜交互、切房与片尾场景，对比原版权威的 `tickHz`、`world/wall`、敌人伤害/命中、RAM、VRAM、CPU 与冷启时间。
- **验收标准**：双平台稳定达成 `world/wall >= 0.98`、`tickHz >= 19.5`、单房 **VRAM < 100 MB**、**RAM < 800 MB**、战斗 AI 无卡死，且 L2 裁剪版 `Content/`（~0.7 GB）跑通全流程。

### M5.3 空房休眠唤醒与单机多房托管网关（预计 4–6 天）

- **目标**：交付面向亲友团/社区自建（BYO 正版目录）的「单机多房 + 空房休眠」常驻专用服编排套件。
- **具体任务**：
  1. 编写轻量级房管守护进程（Go / Python）：管理端口池、按房间分配独立 `H2T_SAVED_GAMES_DIR` + `H2T_INSTANCE_ID` + `h2tSaveDir`，提供房间码/HTTP 入口转发。
  2. 集成空房休眠状态机：监听权威状态 `connectedPlayers == 0` 超过阈值（默认 5 分钟）→ 触发 `H2TSave` 校验摘要落盘 → 优雅退出进程；有玩家重连房间码时 3–6 秒拉起新进程并自动加载 `h2tsave.cur`。
  3. 提供开箱即用的 BYO 部署模板：
     - Windows 单机多开服务脚本（兼顾方案 2 与方案 3b 玩家闲置主机）；
     - Linux `docker-compose.yml`（内含 Wine/Proton + Xvfb + vkd3d-proton + Lavapipe + 网关，游戏本体由用户本地目录只读卷 `-v /host/hades2:/game:ro` 挂载，**镜像内零版权文件**）。
  4. 单机多开压力测试（4C8G Linux 无卡机并发 4–6 活跃房；单 GPU 机并发 10+ 活跃房，验证 `tickHz` p95 抖动与进程崩溃自愈）。
- **验收标准**：空闲房间 0 RAM/VRAM 占用，唤醒到访客进房端到端耗时 `< 10 s`，连续 24 小时多房轮换压测零存档损坏。

### M5.4 零租金可迁移主机与存档漫游（预计 3–5 天，可与 M5.1/M5.2 并行推进）

- **目标**：交付面向所有公开玩家的「零租金、零合规风险、类 7×24 永久共享档」默认方案（方案 4）。
- **具体任务**：
  1. **补齐 `h2t_save` 夜内房间恢复**：当前 [`src/hack/h2t_save.lua:24-26`](../../src/hack/h2t_save.lua#L24-L26) 已落盘 `CurrentRun` 与 `StartNextMap`，但恢复时尚未执行地图跳转到已存房间；将 `tools/dual/reset.lua` 的检查点切图恢复能力合入 `h2t_save` 正式路径，使接棒房主可直接在中断的那一间房继续打完该夜。
  2. **存档漫游与乐观锁租约**：实现极简存档同步协议（支持对象存储 S3/R2 预签名 URL、私有 Git 仓库、或轻量化房间信令服中转），每次切房 `H2TSave` 后异步上传几百 KB 压缩 `h2tsave.cur`（带单调递增 `seq` 与世界/分席摘要防分叉）。
  3. **房主交接与断线自愈**：结合 D108 Steam Lobby 元数据记录当前房主与最新 `save_seq`；原房主正常离开时触发最终落盘并广播交接，剩余成员中按既定优先级（或手动点击）自动拉起本地权威并通知其余访客重连。
- **验收标准**：3 人联机中途原房主强退/关机，剩余 2 人在 15 秒内由新房主拉起最新 `h2tsave.cur` 恢复同一夜房间、各自资源/祝福/分席数据 100% 吻合，且原房主次日重新加入时以访客身份无缝取回个人席位进度。

---

## 附录：离线取证脚本与复现说明

本报告全部二进制与脚本证据均由以下只读脚本自动生成（默认指向 Steam 安装目录 `C:\Program Files (x86)\Steam\steamapps\common\Hades II`，绝不写入游戏目录或存档目录）：

1. [`tools/research/headless_binary_audit.py`](../../tools/research/headless_binary_audit.py)：解析 `Ship\Hades2.exe` / `Release\Hades2.exe` 与全部依赖 DLL 的 PE 节、导入表、延迟导入表、TLS/Debug 目录；通过 `Ship\dbghelp.dll` 枚举 `Hades2.pdb` 全部 18,787 符号；统计 `Content/` 11.23 GB 全目录构成。
2. [`tools/research/headless_deep_inspect.py`](../../tools/research/headless_deep_inspect.py)：对 1,289 个 `ConfigOptions` 符号、CLI 标志字符串与渲染/音频/窗口/平台 PDB 符号分类输出结构化清单。
3. [`tools/research/headless_forensics.py`](../../tools/research/headless_forensics.py) 与 [`tools/research/headless_forensics_3.py`](../../tools/research/headless_forensics_3.py)：调用 MSVC `dumpbin.exe` 并结合 PDB 符号与 `.rdata` 字符串回注，反汇编取证 `getAvailableAdapters`（`0x1F320`）、`AddDeviceFast`（`0x1F500`）、`AddDevice`（`0x20100`）、`initRenderer`（`0x213B0`）、`AudioManager::Initialize`（`0x6C970`）、`FModStartup`（`0x6CC30`）、`ScriptAction::PlaySpeech`（`0x215870`）、`WindowsMain`（`0x1B600`）、`App::UpdateAndDraw`（`0x62CD0`）、`App::Draw`（`0x63EE5`）、`ForgeRenderer::CmdRecord_EndFrame`（`0x1F9EB0`）、`GameAssetManager::LoadPackage`（`0x1A34E0`）、`Bink::OpenMovie`（`0x196DC0`）、`StartApp`（`0x2FF650`）、`SteamWrapper::Initialize`（`0x308720`）以及 62 个核心 `ConfigOptions` 默认值与 `.bind` SteamStub 节头。
