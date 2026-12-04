# Steamworks 运行时桥接与 SDR 中继传输层（D108）

本目录实现纯运行时动态绑定的 Steamworks 桥接模块（不静态链接私有 Steamworks SDK `.lib`、不主动 `LoadLibrary("steam_api64.dll")`、不调用 `SteamAPI_ManualDispatch_Init`），面向 Hades II Steam v1.143476（`SteamUser023`、`SteamFriends018`、`SteamMatchMaking009`、`SteamUtils011`、`SteamNetworkingSockets013`、`SteamNetworkingUtils004`）。

## 独立构建（Windows x64 / VS 2022 / CMake / Ninja）

```powershell
# 在 VS 2022 x64 Native Tools 环境下执行（示例输出至临时目录，不污染工作区）：
cmake -S native/steam-bridge -B build/steam-bridge -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/steam-bridge
```

产物：
- `h2t_steam_bridge.dll`：完整 `extern "C"` 导出符号（Lobby、好友邀请覆层弹窗、SDR 中继 P2P 收发、连接信息）。
- `native_steam_bridge_test.exe`：离线 C++20 单元测试（ABI 偏移 `static_assert`、无 Steam 降级、`+connect_lobby` 命令行解析、全套 Mock Steamworks 回调与 SDR 双向帧传输）。

## 接入 Hell2Modding `rom.data`

在下一 Release 重建 Hell2Modding 加载器时，将 `steam_abi.hpp`、`steam_bridge.hpp`、`steam_bridge_lua.hpp` 复制到加载器 `src/lua_extensions/bindings/hades/`，并在 `data.cpp` 的 `rom.data` 绑定处加入：

```cpp
#include "steam_bridge_lua.hpp"
// ...
h2t_steam_lua::bind(ns);
```

所有 64 位 `steamId64` / `lobbyId` 跨 Lua 边界均以十进制字符串传递，避免 Lua 5.2/5.3 双精度浮点 53 位精度丢失。
