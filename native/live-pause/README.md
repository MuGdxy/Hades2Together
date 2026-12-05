# 原生 C++20 联机系统暂停菜单（PauseScreen）不冻结本地世界模块

本目录实现基于 `Hades2.pdb`（Steam v1.143476）核验结果的联机 `PauseScreen` 实时世界保活原生 Hook，使玩家在联机对局打开 Esc 系统菜单（及设置/改键/分辨率/确认退出等子菜单）时：

- **本地世界与队友木偶照常运转**：`world[0]` 保持 `1`，`sgg::World::Update`、动画、物理与 `active-sample-runtime.hpp` 不卡死；
- **FMOD 音效自动保活**：`sgg::AudioManager::Update` 不读 `world[0]`，`PauseScreen` 原版仅施加 `0.3s` 轻度低通滤波；
- **按键不穿透给英雄**：原生 `Player::HandleInput` 因顶层界面 `AllowUnitInput (+0x261) == 0` 已跳过角色移动/攻击，Hook 2 额外在 `PauseScreen` 在栈期间屏蔽 `sgg::PlayerManager::HandleInput` 尾部的 `Script::CheckControlPressed` / `CheckControlReleased`（防止交互/礼赠/图鉴/祝福热键穿透），Lua 侧同时把 `rom.data.h2t_is_pause_menu_open()` 并入 `menuOpen` 停止采样上报；
- **单机 0 影响**：全局原子开关 `g_live_pause_enabled` 默认 `false`，单机与未启用会话 100% 透传原版逻辑。

## Hook 与导出接口清单

| 符号 / 接口 | 职责 |
| :--- | :--- |
| `rom.data.h2t_set_live_pause(bool enabled)` | 启停 `g_live_pause_enabled`（默认 `false`；仅联机客端 `role == "play"` 且已入房启用，断线/卸载复位） |
| `rom.data.h2t_is_pause_menu_open()` | 只读检查 `App::Instance()->screenManager->GetScreen(0x100003) != nullptr` |
| `rom.data.h2t_live_pause_status()` | 诊断读回表（`enabled`、`pauseMenuOpen` 及 Hook 1–3 计数） |
| **Hook 1** `sgg::PauseScreen::PauseScreen` (`0x17E730`) | `g_live_pause_enabled` 为真且构造前 `world[0] != 0` 时，调用原构造后将 `world[0]` 恢复为 `1` |
| **Hook 2** `sgg::PlayerManager::HandleInput` (`0x1CCE70`) | `g_live_pause_enabled` 且 `PauseScreen` 在栈上时，用 RAII 临时掩蔽 `world[0] = 0`，保留 `InputHandler::HandleInput` 菜单导航并跳过脚本派发 |
| **Hook 3** `sgg::World::Update` (`0x2CA4D0`) | 当 `UseMouse == false` 且手柄断连（`player[1] == 0`）且 `PauseScreen` 已在栈上时，用 RAII 临时掩蔽 `sgg::ConfigOptions::UseMouse = 1` 跳过 `0x2CA50B..0x2CA663`，避免每帧堆叠构造第二个 `PauseScreen` |

## 离线编译与 MSVC 单元测试（`/std:c++20 /W4 /WX`）

```powershell
python -m unittest tests/test_native_live_pause.py -v
```

自动通过 VS 2022 `vcvars64.bat` + CMake + Ninja 编译并运行：
- `h2t_live_pause_hooks.dll`（导出 C 契约接口供 `ctypes` 校验）
- `native_live_pause_hooks_test.exe`（覆盖单机透传、Hook 1–3 行为、异常安全 RAII 恢复、子菜单栈、重复弹窗防重入）

## 合入 `Hell2Modding` 构建 `d3d12.dll`

在已叠合 `native/host-input/loader.patch`、`native/headless/loader.patch` 与 `native/steam-bridge` 的 `Hell2Modding` 源码目录（如 `../h2t-v010-loader`）中一键叠合并构建：

```powershell
$livePause = (Resolve-Path native/live-pause).Path
git -C ../h2t-v010-loader apply "$livePause/loader.patch"
Copy-Item "$livePause/live_pause_*.hpp" ../h2t-v010-loader/src/lua_extensions/bindings/hades/
cmake -S ../h2t-v010-loader -B ../h2t-v010-loader/build -G Ninja -DFINAL=YES -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_DISABLE_FIND_PACKAGE_Lua=ON
cmake --build ../h2t-v010-loader/build --target Hell2Modding
```
