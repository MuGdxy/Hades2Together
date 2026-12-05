# 原生 C++20 无头权威补丁模块（D111 / M5.1 + M5.2）

本目录实现 [`docs/research/headless-authority.md`](../../docs/research/headless-authority.md) §2.3 设计的 6 点精准无头权威端原生 Hook（H1–H6）。

> **安全边界**：
> - **默认 100% 关闭**（不设环境变量时零钩子、零开销、零影响普通玩家客户端）；
> - **绝不修改磁盘上的 `Hades2.exe`，绝不触碰或绕过 SteamStub `.bind` 或任何 DRM**；
> - **严格保护四大渲染-逻辑耦合红线**：
>   1. H2 解除 `WindowsMain`（`0x1B9A0`）`gWindowDesc->minimized`（`+0x40`）停帧；
>   2. H4 绝不跳过 `sgg::App::Draw`（`0x63EE5`）内的 `EntityCommandBuffer::RunCommands`，仅空消费 `RenderCommands` 命令环并跳过 D3D12 DrawCall / `Present`；
>   3. H3 将 H2T Lua 主泵 `frame()` 桥接至 `sgg::IrisMainApp::Update`（`0x304EB0`），与 `IDXGISwapChain::Present` 解耦；
>   4. H5 保留 `LoadManifest`（`0x1A3842`）与动画时钟/Granny3D 推进，仅将 `ReadTexture2D`（`0x1A4F20`）重定向至共享 1×1 占位纹理。

## 环境变量开关

| 环境变量 | 默认值 | 对应 Hook | 语义 |
| :--- | :--- | :---: | :--- |
| `H2T_HEADLESS` | 未设置 (`0`) | 总开关 | 设为 `1`/`true` 时默认开启 H1–H5；设为 `0`/`false` 时强制关闭 H1–H5 |
| `H2T_HEADLESS_ALLOW_WARP` | 跟随总开关 | **H1** | 清零 `IDXGIAdapter1::GetDesc1` 的 `DXGI_ADAPTER_FLAG_SOFTWARE`（`0x2`），放行 Windows WARP 与 Linux Lavapipe |
| `H2T_HEADLESS_NO_MINIMIZE_PAUSE` | 跟随总开关 | **H2** | 清零 `gWindowDesc->minimized`（`+0x40`），支持 `SW_MINIMIZE` / `SW_HIDE` 满速运行 |
| `H2T_HEADLESS_APP_UPDATE_PUMP` | 跟随总开关 | **H3** | 在 `sgg::IrisMainApp::Update` 驱动 `rom.data.h2t_headless_on_update(frame)`，取代 `add_always_draw_imgui` |
| `H2T_HEADLESS_NULL_RENDER` | 跟随总开关 | **H4** | 空消费 `RenderCommands::Run`（`READ = WRITE` + 延迟析构），跳过 `CmdRecord_EndFrame` 的 `Present` 并按目标帧率节流 |
| `H2T_HEADLESS_NULL_TEXTURE` | 跟随总开关 | **H5** | 保留 `LoadManifest`，将 `ReadTexture2D` 绑定至单一 1×1 占位纹理 |
| `H2T_INSTANCE_ID` | 未设置 | **H6** | 合法 ASCII 标识（`[A-Za-z0-9._-]`，≤64 字符）时，将 `CreateMutexA("Local\\sg_Hades II")` 透明改写为 `"Local\\sg_Hades II_<id>"` |
| `H2T_HEADLESS_TARGET_FPS` | `60` | **H4** | 跳过 `Present` 时的无头帧率节流目标（裁剪区间 `[1, 360]`） |

## 离线编译与单元测试（MSVC `/std:c++20 /W4 /WX`）

```powershell
python -m unittest tests/test_native_headless.py -v
```

自动通过 VS 2022 `vcvars64.bat` + CMake + Ninja 编译：
- `h2t_headless_hooks.dll`（导出诊断与契约 C API，供 `ctypes` 与探针调用）
- `native_headless_hooks_test.exe`（完整 H1–H6 契约、红线保护与默认透传单测）

## 合入 `Hell2Modding` 加载器（重建 `d3d12.dll`）

在已应用 `native/host-input/loader.patch` 的 `Hell2Modding` 检出目录中叠合本模块：

```powershell
$headless = (Resolve-Path native/headless).Path
git -C ../h2t-input-loader apply "$headless/loader.patch"
Copy-Item "$headless/headless_*.hpp" ../h2t-input-loader/src/lua_extensions/bindings/hades/
cmake --build ../h2t-input-loader/build --target Hell2Modding
```

加载器向 Lua 暴露两个接口：
- `rom.data.h2t_headless_status()`：返回当前启用标志、实例 ID、目标 FPS 与 H1–H6 实时计数；
- `rom.data.h2t_headless_on_update(fn)`：注册/替换/清除 H3 `App::Update` 回调（供 `src/reload.lua` 接管权威主泵）。

## 本地无头启动器与一键本地开房（`--with-client`）

使用 [`tools/headless/launch_authority.py`](../../tools/headless/launch_authority.py) 启动隔离无头权威端（自动注入 `H2T_SAVED_GAMES_DIR`、`H2T_INSTANCE_ID`、`H2T_HEADLESS=1` 及全部引擎低开销 CLI 开关，并校验真实 `Saved Games\Hades II` 零改动）：

```powershell
# 1. 离线预览启动参数（不拉起游戏）
python tools/headless/launch_authority.py --dry-run --instance-id room1

# 2. 玩家本机一键开房：后台拉起隐藏低显存无头权威端 -> 等待 /api/status 就绪 -> 自动拉起前台正常客机连接 127.0.0.1:27780
python tools/headless/launch_authority.py --with-client --wait-for-client-exit --instance-id myhost

# 3. 离线校验 --with-client 双进程计划
python tools/headless/launch_authority.py --dry-run --with-client --wait-for-client-exit --instance-id myhost
```

`--with-client` 模式下，后台权威进程启用 `H2T_HEADLESS=1` 与隐藏窗口（合入 H4/H5 加载器后显存 `< 80 MB`），玩家前台客机进程强制设置 `H2T_HEADLESS=0` 保持原版完整画面与音效，且无需第二套 Steam 账号。

