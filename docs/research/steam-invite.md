# D108: Steam 好友邀请、Steam Lobby 与 ISteamNetworkingSockets (SDR 中继) ABI 侦察与架构设计

> 分支：`h2t-steam-invite`（下个 Release，不合入当前 Release）  
> 目标：通过 Steam 原生好友邀请 + Steam Lobby + Valve SDR（Steam Datagram Relay）官方免费中继实现免公网 IP / 免端口转发 / 免第三方内网穿透的联机体验，同时在无 Steam 环境下 100% 透明退化，严守 D040 客机平台屏蔽底线。

---

## 1. 实机二进制侦察结论（Steam v1.143476）

对本机已安装的 Hades II（`C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship\`）执行 PE 导入/导出表与机器码桩核验，结果如下：

| 文件 | 字节数 | SHA-256 | 关键结论 |
|---|---:|---|---|
| `steam_api64.dll` | 319,128 | `E6D9BAFB9A41E42FBA7B21553DB49F8719027AF3F0DEB23FF86CFC44D60E776D` | **1,064** 个具名导出，含完整 Flat C API、SDR NetworkingSockets v013、NetworkingUtils v004 |
| `Hades2.exe` | 6,432,432 | `A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC` | 0 个静态 Steam IAT 项；通过 **PE Delay-Load Directory (Dir #13)** 延迟加载 8 个 `steam_api64.dll` 符号 |

### 1.1 `Hades2.exe` 延迟导入的 8 个 `steam_api64.dll` 符号

实机 PE Delay-Load 表确凿证明游戏仅导入以下 8 个 Steam 入口：

1. `SteamInternal_SteamAPI_Init`
2. `SteamInternal_ContextInit`
3. `SteamInternal_FindOrCreateUserInterface`
4. `SteamAPI_GetHSteamUser`
5. `SteamAPI_RegisterCallback`
6. `SteamAPI_UnregisterCallback`
7. `SteamAPI_RunCallbacks`
8. `SteamAPI_Shutdown`

**关键观察**：`Hades2.exe` **未导入**任何 `SteamAPI_ManualDispatch_*` 符号。

### 1.2 实机确认的 Steamworks 接口版本（SDK v1.62+）

在 `steam_api64.dll` 与 `Hades2.exe` 两处字符串中完全一致地确认了接口版本号，且 `steam_api64.dll` 均导出了对应的版本化 Flat 访问器：

| 接口 | 精确版本字符串 | Flat 访问器导出符号 | 用途 |
|---|---|---|---|
| `ISteamUser` | `SteamUser023` | `SteamAPI_SteamUser_v023` | `BLoggedOn`、`GetSteamID` |
| `ISteamFriends` | `SteamFriends018` | `SteamAPI_SteamFriends_v018` | `GetPersonaName`、`GetFriendPersonaName`、`ActivateGameOverlayInviteDialog` |
| `ISteamMatchmaking` | `SteamMatchMaking009` | `SteamAPI_SteamMatchmaking_v009` | `CreateLobby`、`JoinLobby`、`LeaveLobby`、`SetLobbyData`、`GetLobbyData`、`GetLobbyOwner`、`GetNumLobbyMembers`、`GetLobbyMemberByIndex` |
| `ISteamUtils` | `SteamUtils011` | `SteamAPI_SteamUtils_v011` | `IsAPICallCompleted`、`GetAPICallResult`、`GetAppID` |
| `ISteamNetworkingSockets` | `SteamNetworkingSockets013` | `SteamAPI_SteamNetworkingSockets_SteamAPI_v013` | `CreateListenSocketP2P`、`CloseListenSocket`、`ConnectP2P`、`AcceptConnection`、`CloseConnection`、`SendMessageToConnection`、`ReceiveMessagesOnConnection`、`FlushMessagesOnConnection`、`GetConnectionInfo`、`GetConnectionRealTimeStatus`、`RunCallbacks` |
| `ISteamNetworkingUtils` | `SteamNetworkingUtils004` | `SteamAPI_SteamNetworkingUtils_SteamAPI_v004` | `InitRelayNetworkAccess`、`GetRelayNetworkStatus`、`SetGlobalCallback_SteamNetConnectionStatusChanged`、`SetGlobalCallback_SteamRelayNetworkStatusChanged` |

> 注意：`SteamFriends` 为 **018**（而非旧版 017），`SteamNetworkingSockets` 为 **013**（而非旧版 012）。同时 `steam_api64.dll` 也导出 `SteamInternal_FindOrCreateUserInterface` + `SteamAPI_GetHSteamUser` 作为通用接口查找回退。

### 1.3 Flat C API 桩代码与结构体偏移机器码核验

直接读取 `steam_api64.dll` 中目标导出 RVA 的 x64 机器码，确认了全部高风险 ABI 细节：

1. **`CSteamID` 返回值约定**（`SteamAPI_ISteamUser_GetSteamID` @ `0x0029F0`、`GetLobbyOwner` @ `0x002270`、`GetLobbyMemberByIndex` @ `0x002250`）：
   - 桩代码内部在栈上分配临时 `CSteamID` 并将其指针作为隐藏参数传给 C++ 虚函数，随后执行 `mov rax, [rax]` 直接在 `RAX` 返回 `uint64_t` SteamID64。因此 C/C++ 动态绑定可直接声明返回类型为 `std::uint64_t`，无任何隐藏返回指针错位风险。
2. **`SteamNetworkingIdentity` 布局**（`Clear` @ `0x003060`、`SetSteamID64` @ `0x0033E0`、`GetSteamID64` @ `0x003170`）：
   - `SetSteamID64` 机器码：`C7 01 10 00 00 00`（`m_eType = 16`）、`C7 41 04 08 00 00 00`（`m_cbSize = 8`）、`48 89 51 08`（`m_steamID64` 在 `+0x08`）。
   - `Clear` 清零 136 字节（`0x88`），`#pragma pack(push, 1)`，总大小 **136 字节**。
3. **`SteamNetworkingMessage_t` 布局**（`Release` @ `0x0034B0`）：
   - 机器码 `48 FF A1 B8 00 00 00` = `jmp qword ptr [rcx + 0xB8]`，直接证实 `m_pfnRelease` 位于偏移 `+0xB8`（`m_pData` @ `+0x00`，`m_cbSize` @ `+0x08`，`m_conn` @ `+0x0C`，`m_identityPeer` @ `+0x10`..`+0x97`，`m_nConnUserData` @ `+0x98`，`m_usecTimeReceived` @ `+0xA0`，`m_nMessageNumber` @ `+0xA8`，`m_pfnFreeData` @ `+0xB0`，`m_pfnRelease` @ `+0xB8`）。
4. **`CloseConnection` 5 参数约定**（`0x0022C0`）：
   - 机器码首条指令 `0F B6 44 24 28` 读取第 5 参数 `bool bEnableLinger`，与 `(ISteamNetworkingSockets*, HSteamNetConnection, int nReason, const char* pszDebug, bool bEnableLinger)` 完全吻合。
5. **Windows x64 回调结构体对齐**：
   - Windows x64 使用 `VALVE_CALLBACK_PACK_LARGE`（`#pragma pack(push, 8)`）：
     - `GameLobbyJoinRequested_t`（`k_iCallback = 333`）：16 字节
     - `LobbyEnter_t`（`k_iCallback = 504`）：24 字节
     - `LobbyDataUpdate_t`（`k_iCallback = 505`）：24 字节
     - `LobbyChatUpdate_t`（`k_iCallback = 506`）：32 字节
     - `LobbyCreated_t`（`k_iCallback = 513`）：16 字节
     - `SteamNetConnectionInfo_t`：696 字节（`m_identityRemote` @ `+0x00`, `m_hListenSocket` @ `+0x90`, `m_idPOPRelay` @ `+0xAC`, `m_eState` @ `+0xB0`, `m_eEndReason` @ `+0xB4`, `m_szEndDebug` @ `+0xB8`, `m_szConnectionDescription` @ `+0x138`）
     - `SteamNetConnectionStatusChangedCallback_t`（`k_iCallback = 1221`）：712 字节（`m_hConn` @ `+0x00`, `m_info` @ `+0x08`, `m_eOldState` @ `+0x2C0`）
     - `SteamNetConnectionRealTimeStatus_t`：120 字节（`m_eState` @ `+0x00`, `m_nPing` @ `+0x04`, `m_cbPendingReliable` @ `+0x28`, `m_cbSentUnackedReliable` @ `+0x2C`）
     - `SteamRelayNetworkStatus_t`（`k_iCallback = 1281`）：272 字节

---

## 2. 回调防冲突设计（绝不破坏 `Hades2.exe` 主循环）

### 2.1 为什么严禁调用 `SteamAPI_ManualDispatch_Init()`

Steamworks SDK 规范明确指出：**在同一进程中，`SteamAPI_ManualDispatch_Init()` 一旦调用即会永久接管全局回调派发管线并导致 `SteamAPI_RunCallbacks()` 失效**。由于 `Hades2.exe` 已通过延迟导入在主循环持续调用 `SteamAPI_RunCallbacks()` 并通过 `SteamAPI_RegisterCallback()` 监听自身的 Steam Input / Overlay / Cloud Save 回调，本桥接层**绝不调用任何 `SteamAPI_ManualDispatch_*` 接口**，也**绝不调用 `SteamAPI_Init*` 或 `SteamAPI_Shutdown`**。

### 2.2 零冲突回调接入策略

本桥接层采用三路完全兼容 `Hades2.exe` 主循环的机制：

1. **纯 `GetModuleHandleA("steam_api64.dll")` 被动绑定**：
   - 不调用 `LoadLibraryA`。若 `Hades2.exe` 未加载 `steam_api64.dll`（例如离线测试、Trio 多开或非 Steam 版）或 `ISteamUser::BLoggedOn()` 返回 `false`，桥接层立即返回 `available = false`，不注册任何回调，零副作用。
2. **异步 CallResult（`CreateLobby` / `JoinLobby`）使用 `ISteamUtils` 句柄轮询**：
   - `CreateLobby` / `JoinLobby` 返回 `SteamAPICall_t` 句柄后登记在桥接层内部待决列表；每次 Lua 调用 `poll_events()` 时，对每个待决句柄调用 `SteamAPI_ISteamUtils_IsAPICallCompleted` + `SteamAPI_ISteamUtils_GetAPICallResult` 读取 `LobbyCreated_t` / `LobbyEnter_t`。
   - 优点：不占用 `SteamAPI_RegisterCallResult`，彻底消除 `CCallbackBase` 二重载调用风险，且在 `poll_events()` 线程安全地同步消费。
3. **广播回调使用标准 MSVC `CCallbackBase` + `ISteamNetworkingUtils` 全局回调**：
   - `GameLobbyJoinRequested_t` (333)、`LobbyDataUpdate_t` (505)、`LobbyChatUpdate_t` (506)：通过与 `steam_api64.dll` 同编译器（MSVC x64）编译的标准 `CCallbackBase` 子类向 `SteamAPI_RegisterCallback` 注册；回调体内仅加锁向有界事件队列（上限 256 条）推入值拷贝，不做任何重逻辑或 Lua 重入，卸载/关闭时调用 `SteamAPI_UnregisterCallback`。
   - `SteamNetConnectionStatusChangedCallback_t` (1221) 与 `SteamRelayNetworkStatus_t` (1281)：通过 `ISteamNetworkingUtils::SetGlobalCallback_*` 注册纯 C 函数指针（`Hades2.exe` 未使用 `ISteamNetworkingSockets`，无任何竞争者），并在 `poll_connections()` 中调用 `ISteamNetworkingSockets::RunCallbacks()` 确保连接状态事件及时入队。
4. **冷启动命令行 `+connect_lobby <lobbyId>`**：
   - 首次 `poll_events()` 时解析 `GetCommandLineW()`（或注入的命令行字符串）中的 `+connect_lobby <uint64>`，仅触发一次 `connect_lobby_arg` 事件（等同于好友接受邀请启动游戏），由 `src/net/steam_lobby.lua` 自动入房并连接房主。

---

## 3. D040 客机平台屏蔽边界保证

`src/hack/guest_gate.lua` 中的 `Gate.PLATFORM` 屏蔽 5 个游戏引擎平台入口：

- `UnlockAchievement`
- `SetRichPresence`
- `SendProgressionEvents`
- `ClipEvent`
- `LoadCheckpoint`

D108 的 Steam 桥接层：
- **仅使用** `ISteamUser`（只读登录态与 SteamID64）、`ISteamFriends`（只读昵称与 `ActivateGameOverlayInviteDialog` 好友邀请弹窗）、`ISteamMatchmaking`（Lobby 建房/入房/元数据）、`ISteamUtils`（APICall 轮询）、`ISteamNetworkingSockets` / `ISteamNetworkingUtils`（SDR 加密中继传输）；
- **严禁调用** `SetRichPresence`、`ClearRichPresence`、`ISteamUserStats`（成就/统计）、`ISteamTimeline`（ClipEvent）、`ISteamRemoteStorage`（云存档）；
- **严禁修改或削弱** `Gate.PLATFORM` 与 `Gate.PERSIST` 的任何一条门禁规则。

---

## 4. 模块与接口同构设计

### 4.1 C++ 原生桥接（`native/steam-bridge/`）

- `steam_abi.hpp`：经实机核验的 Steamworks v1.62 Flat C ABI 类型、常量、`static_assert` 偏移/尺寸证明与 `GetModuleHandleA` 动态解析表。
- `steam_bridge.hpp`：头文件核心 `h2t_steam::Bridge`（支持真实 `steam_api64.dll` 与单测注入 `ApiTable`）。
- `steam_bridge_dll.cpp` + `CMakeLists.txt`：编译输出独立 `h2t_steam_bridge.dll`（`extern "C"` 完整导出符号）。
- `steam_bridge_lua.hpp`：`sol::table` 绑定器，向 `rom.data` 暴露 `h2t_steam_*` 函数族：
  - `h2t_steam_available()`、`h2t_steam_local_user()`
  - `h2t_steam_create_lobby(maxMembers, lobbyType)`、`h2t_steam_join_lobby(lobbyId)`、`h2t_steam_leave_lobby()`
  - `h2t_steam_set_lobby_data(key, val)`、`h2t_steam_get_lobby_data(lobbyId, key)`、`h2t_steam_lobby_members(lobbyId)`
  - `h2t_steam_open_invite_dialog(lobbyId)`、`h2t_steam_poll_events()`
  - `h2t_steam_init_relay()`、`h2t_steam_relay_status()`
  - `h2t_steam_listen_p2p(virtualPort)`、`h2t_steam_close_listen_socket(handle)`、`h2t_steam_accept_connection(conn)`、`h2t_steam_poll_connections()`
  - `h2t_steam_connect_p2p(hostSteamId64, virtualPort)`
  - `h2t_steam_send_reliable(conn, bytes)`、`h2t_steam_recv_messages(conn, maxCount)`、`h2t_steam_close_connection(conn)`、`h2t_steam_connection_info(conn)`

### 4.2 Lua 传输同构层（`src/net/steam_transport.lua`）

与 `src/net/tcp.lua` 的 `Stream` 接口完全同构（`send`、`flush`、`drain`、`pending`、`finish`、`close`、热重载 `adopt`、`snap2` 最新帧覆盖背压、`Codec` 长度前缀编码/解码）：

- 权威端 `src/authority/server.lua`：
  - 保留原有 TCP 监听，支持可选并发挂载 Steam P2P 监听器（`Server:attachSteam(steamApi, virtualPort)` 或 `Server.live(..., opts)`），使**房主本机 `127.0.0.1` 客机 + 公网 Steam 好友（经 SDR）同时混连同一权威进程**；
  - `Server:poll()` 同时接受 TCP 与 Steam P2P 连接，并将两类流统一放入 `self.peers`；`Tcp.adopt` 只迁移 TCP 流，Steam 流由 `SteamTransport.adopt` 迁移；
  - `Server:close()` 同时清理 TCP listener 与 Steam listen socket 及所有 P2P 连接。
- 客机端 `src/client/connection.lua` 与 `src/client/play.lua`：
  - `Client.connectSteam(steamApi, hostSteamId64, virtualPort, name, view, connectSeconds, clock)`：经 SDR `connect_p2p` 建立同构 `SteamTransport.Stream`，同样套用 D040 `Client.guard` 白名单守卫；
  - `Play` 支持 `config.transport = "tcp" | "steam"`（默认 `"tcp"`，兼容零配置退化），并支持由 `SteamLobby` 收到邀请后动态切入目标房主 `steamId64 + virtualPort`。

### 4.3 Steam Lobby 状态机（`src/net/steam_lobby.lua`）

- 房主建房：`createLobby(maxMembers, lobbyType)` -> 收到 `lobby_created` 后自动写入联机元数据：
  - `h2t_ver`（模组版本）
  - `h2t_host`（房主 `steamId64`）
  - `h2t_vport`（SDR 虚拟端口，默认 `0`）
  - `h2t_state`（`"open"` / `"in_run"` / `"closed"`）
- 好友邀请：`openInviteDialog()` 调用 `ISteamFriends::ActivateGameOverlayInviteDialog(lobbyId)` 拉起 Steam 原生好友邀请覆层弹窗。
- 好友接受邀请：
  - 运行中点击 Steam 好友邀请 -> 收到 `game_lobby_join_requested` -> 自动 `joinLobby(lobbyId)`；
  - 冷启动通过 Steam 邀请启动 -> 收到 `connect_lobby_arg` -> 自动 `joinLobby(lobbyId)`；
  - 收到 `lobby_enter`（成功）-> 读取 `h2t_host` / `h2t_vport` / `h2t_ver` -> 触发 `onJoinHost(hostSteamId64, virtualPort, lobbyId)` 回调切入客机 SDR 连接。
- 身份绑定：`identityName(fallbackName)` 返回带 Steam 昵称/SteamID 绑定的安全显示名（严格满足 `Messages.validPlayerName` <= 64 字节、无控制字符），无 Steam 时 100% 回退 `config.playerName`。

### 4.4 配置、权威控制页与热重载接线

- `src/config.lua`：新增 `steamEnabled = true`、`steamVirtualPort = 0`、`steamLobbyType = "friends_only"`、`transport = "tcp"`、`steamHostId = nil`（全可选，默认零 Steam 环境完全无感退化）。
- `src/authority/web.lua` & `src/authority/web_ui.lua`：
  - `/api/status` 新增 `steam` 字段（`available`、`user`、`relay`、`lobby`、`peers`）；
  - `/api/steam`（同源 POST JSON，带与 `/api/cmd` 相同的 Origin/Content-Type 防护）支持动作：`create_lobby`、`invite`、`join_lobby`、`leave_lobby`、`init_relay`、`status`；
  - 运维面板新增「Steam 好友联机（SDR 中继）」卡片（展示 Steam 可用性、本机 Steam 账号、SDR 中继状态、Lobby ID、一键创建好友房 / 邀请 Steam 好友 / 离开房间 / 加入指定 Lobby ID），零 Steam 时优雅展示「未检测到 Steam 客户端（本地 TCP 模式正常可用）」。
