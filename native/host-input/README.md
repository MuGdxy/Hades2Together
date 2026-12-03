# 原版席位输入采样器、访客武器与文件夹重定向

本目录保留在 Steam v1.143476 使用的原版采样、多席位 Player/Unit 拥有权、任意主武器装备、本地真实设备模拟量/瞄准读回及 `Saved Games` 已知文件夹重定向源码，目标是 Hell2Modding 1.0.125 的 `rom.data` 与进程入口。需要 Windows x64、VS 2022 x64 开发环境、CMake、Ninja 和 Rust（`nightly-2026-11-25-x86_64-pc-windows-msvc`）。以下命令从本仓库根目录执行，目标目录使用新的加载器检出。

```powershell
$overlay = (Resolve-Path native/host-input).Path
git clone https://github.com/SGG-Modding/Hell2Modding.git ../h2t-input-loader
git -C ../h2t-input-loader checkout --detach a80069739d1333591c7ddfb89b606d9101bd31f4
git -C ../h2t-input-loader apply "$overlay/loader.patch"
Copy-Item "$overlay/*.hpp" ../h2t-input-loader/src/lua_extensions/bindings/hades/
cmake -S ../h2t-input-loader -B ../h2t-input-loader/build -G Ninja -DFINAL=YES -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_DISABLE_FIND_PACKAGE_Lua=ON
cmake --build ../h2t-input-loader/build --target Hell2Modding
```

独立 C++ 核心单元测试（无需启动游戏或链接整个加载器，测试 `encode` 六键映射、死区保留、摇杆与鼠标瞄准读回、`SHGetKnownFolderPath` 拦截与透传）：

```powershell
cl /nologo /std:c++20 /EHsc /W4 /WX /utf-8 tests/native_input_core.cpp ole32.lib
.\native_input_core.exe
```

固定目标版本与构建产物校验和（Steam v1.143476）：

- `Hades2.exe`：`A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC`
- `Hades2.pdb`：`DFEBC6219DEAAAA1D96DC03FE2866D14CA621E1836F685FF40E989C81D577EA7`
- `SDL2.dll`：`7457CC5C885505B7EBF9C05AD57881468C3DBBA551B3DF8E18CE5D31A09F6A2C`
- 构建产物 `d3d12_.dll`（`tools/dual/prepare.ps1` `$LoaderHash`）：`F8290228E5EB8E8A19DECEC1BD2C5524F17FD55C85C6BBA8D418E4A1365AAE53`

### 启动环境与 `Saved Games` 已知文件夹重定向（D040）

使用隔离 Ship 目录。将构建产物 `d3d12_.dll` 作为该目录的 `d3d12.dll`，安装本仓库插件及 ENVY。在启动游戏的子进程环境设置：

- `$env:H2T_SAMPLER_SCRATCH_SHIP = (Resolve-Path $ship).Path`：开启采样器与多席位通道。
- `$env:H2T_SAVED_GAMES_DIR = (Resolve-Path "$instance/SavedGames").Path`（可选，测试/多实例隔离）：加载器在 `my_main`（早于 `Hades2.exe` `StartApp` RVA `0x2FF6F6` 的首次查询）挂接当前进程的 `SHELL32.dll!SHGetKnownFolderPath`。仅当 `rfid == FOLDERID_SavedGames`（`{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}`）时用 `CoTaskMemAlloc` 返回该绝对目录，并预创建该目录及其 `Hades II` 子目录（防止 `/alternateloglocation=true` 下首次启动时 `Program.cpp:363 CheckLogFile` RVA `0x2FA220` 因 `Hades II` 子目录尚未创建而报 `FileAccessErrorPC` 停表）；其余已知文件夹原样透传给系统函数，**绝不修改 Windows 注册表**。未设置该环境变量或传入相对路径时不挂钩，保持原版玩家目录行为。Lua 侧可通过 `rom.data.h2t_saved_games_redirect()` 读回 `active`、`hooked`、`status`、`path`、`hits` 与 `passthrough`。

### 采样按键与本地真实设备读回

采样器核对 EXE、PDB、SDL2 的固定 SHA-256 和原版采样位置，为模型 2（标准 Xbox 布局，`dil=0`）虚拟手柄核对全部六个动作控制映射（`SetupControlScheme` RVA `0x12DFB0`）：

- `Rush`（`0x551A40`）：`+0xd0 == 50` -> SDL A（`buttons[0]`，协议位 `8`）
- `Attack1`（`0x5516C0`）：`+0xd0 == 51` -> SDL B（`buttons[1]`，协议位 `1`）
- `Attack2`（`0x5525A0`）：`+0xd0 == 52` -> SDL X（`buttons[2]`，协议位 `2`）
- `Attack3`（`0x5523E0`）：`+0xd0 == 53` -> SDL Y（`buttons[3]`，协议位 `4`）
- `Use`（`0x552140`）：`+0xd0 == 55` -> SDL RightShoulder（`buttons[5]`，协议位 `16`；H2T 会话中每席 `Use` 经 Lua `Game:SeatUse` 执行）
- `Shout`（`0x551960`）：`+0xd0 == 57` -> SDL Right Trigger（`axes[5] = 32767`，`ReadGamePadState` RVA `0x2F24AC` 置位 `GamePadState+0x1F0`，协议位 `32`）

`rom.data.h2t_local_device()` 读取本机非虚拟实体手柄（跳过采样器自己附加的 `SDL_JoystickIsVirtual` 虚拟手柄）的左摇杆连续模拟量（按引擎 `DeadZone` `0x837E0C` 径向死区判零，不重缩放）、右摇杆瞄准向量、实体手柄六键掩码，以及当前进程窗口在前台且未启用 `WS_EX_TRANSPARENT` 鼠标穿透时的客户区鼠标世界坐标（经 `MouseHandler` + `Camera::ScreenToWorldParallax` RVA `0x2B86C0` 换算，不受 `UseMouse=false` 跳过 `Cursor::HandleInput` 更新的影响）。

### 原版 Player、handler 槽位与访客任意主武器

Steam v1.143476 的 `PlayerManager::Instance` 将 Player 向量初始化为两个空指针（`manager+0x18`，RVA `0x5893E/0x5895B`），将 handler 向量初始化为五个空指针（`manager+0x00`，RVA `0x58960/0x58968`）。加载器在 Player 表首次分配时预留四席物理通道（通道 0–3；通道 4 为原版未分配控制器哨兵）。`rom.data.h2t_guest_capacity()` 返回当前表可承载的物理总数（含首席）。

`rom.data.h2t_guest_equip_weapon(seat, load, pub, unitId, equipNames, unequipNames, packageName)` 支持为任意访客席原生 Unit 装备基础英雄武器（`WeaponBlink`、`WeaponSprint`、`WeaponCast`、`WeaponCastArm`）、六把原版主武器中的任意一把及其 `HeroWeaponSets` 衍生集与月神咒术武器：

1. 先对已在角色武器库但不在目标集合中的旧主武器集调用原版 `UnequipWeapon`（强制 `UnloadPackages = false`，防止卸载其他席仍在使用的资源包）。
2. 递归遍历每把目标武器的 swap/add/release 闭包（`WeaponData` `+0x28C`/`+0x290`/`+0x288`），按 `WeaponType`（`+0x30`：`0 = GunWeapon::POOL` `0x550A80`，`1 = BlinkWeapon::POOL` `0x5509C0`，`2 = RamWeapon::POOL` `0x550B40`）统计缺失槽位数，按固定地址升序加锁并核对全部三个引擎池的空闲链表容量，避免池满时原版 `Weapon::Create` 空指针崩溃。
3. 核对所需武器资源包已加载后调用原版 `EquipWeapon` 并读回验证武器库完整性。旧接口 `rom.data.h2t_guest_equip_staff` 原样保留，保持向后兼容。
