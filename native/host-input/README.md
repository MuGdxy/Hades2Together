# 无手柄多席 Player/Unit 拥有权、访客武器与文件夹重定向（D137）

本目录保留在 Steam v1.143476 使用的**零手柄 2–4 席位** `Player`/`PlayerUnit` 拥有权、任意主武器装备与 `Saved Games` 已知文件夹重定向源码，目标是 Hell2Modding 1.0.125 的 `rom.data` 与进程入口。所有虚拟 SDL 手柄与外设采样层已依据 `docs/design/d137-state-closure.md`（§1.2、§9.2、`V-07`）彻底清除。

需要 Windows x64、VS 2022 x64 开发环境、CMake、Ninja 和 Rust（`nightly-2026-11-25-x86_64-pc-windows-msvc`）。以下命令从本仓库根目录执行，目标目录使用新的加载器检出：

```powershell
$overlay = (Resolve-Path native/host-input).Path
git clone https://github.com/SGG-Modding/Hell2Modding.git ../h2t-input-loader
git -C ../h2t-input-loader checkout --detach a80069739d1333591c7ddfb89b606d9101bd31f4
git -C ../h2t-input-loader apply "$overlay/loader.patch"
Copy-Item "$overlay/*.hpp" ../h2t-input-loader/src/lua_extensions/bindings/hades/
cmake -S ../h2t-input-loader -B ../h2t-input-loader/build -G Ninja -DFINAL=YES -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_DISABLE_FIND_PACKAGE_Lua=ON
cmake --build ../h2t-input-loader/build --target Hell2Modding
```

独立 C++ 核心单元测试（无需启动游戏或链接整个加载器，验证无手柄 2–4 席位创建/分配/重连回收、`SHGetKnownFolderPath` 拦截与透传）：

```powershell
cl /nologo /std:c++20 /EHsc /W4 /WX /utf-8 tests/native_input_core.cpp ole32.lib bcrypt.lib
.\native_input_core.exe
```

### `Saved Games` 已知文件夹重定向（D040）

- `$env:H2T_SAVED_GAMES_DIR = (Resolve-Path "$instance/SavedGames").Path`（可选，测试/多实例隔离）：加载器在 `my_main`（早于 `Hades2.exe` `StartApp` RVA `0x2FF6F6` 的首次查询）挂接当前进程的 `SHELL32.dll!SHGetKnownFolderPath`。仅当 `rfid == FOLDERID_SavedGames`（`{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}`）时用 `CoTaskMemAlloc` 返回该绝对目录并预创建 `Hades II` 子目录；其余已知文件夹原样透传，**绝不修改 Windows 注册表**。Lua 侧可通过 `rom.data.h2t_saved_games_redirect()` 读回 `active`、`hooked`、`status`、`path`、`hits` 与 `passthrough`。

### 无手柄 2–4 席位 `Player` 与访客任意主武器

Steam v1.143476 的 `PlayerManager::Instance` 将 Player 向量初始化为两个空指针（`manager+0x18`，RVA `0x5893E/0x5895B`）。加载器在 Player 表首次分配时预留四席容量（通道 `0–3`，通道 `0` 为房主主席，通道 `1–3` 为无手柄访客席；控制器编号 `4` 为原版未分配控制器哨兵，访客 `Player` 始终停靠于 `4` 且 `Owner.handler == 0`，不调用 `AssignController`，不依赖物理或虚拟手柄，不要求 `AllowControlHotSwap=false` 或 `UseMouse=false`）。

冻结的 Lua 绑定（`rom.data.*`）：

- `rom.data.h2t_guest_capacity() -> uint32`：返回当前 `PlayerManager` 可承载的物理席位总数（`2..4`，未初始化时 `0`）。
- `rom.data.h2t_guest_seats() -> table<1..N, uint64>`：返回当前已发布访客席位逻辑 ID 列表。
- `rom.data.h2t_guest_owner(hostId, epoch, pointId, retain [, seat=2 [, reserve=false]]) -> table`：无手柄创建/维护/回收访客原生 `Player` 与 `PlayerUnit`，返回 `{ id?, epoch, publication?, lane?, padLess=true, status }`。
- `rom.data.h2t_guest_actor([seat=2]) -> table`：读回已发布访客 `PlayerUnit` 的原生 Lua 表 `{ id?, load?, empty?, actor? }`。
- `rom.data.h2t_guest_equip_weapon(seat, load, publication, unitId, equipNames [, unequipNames [, packageName]]) -> string`：按 Gun/Blink/Ram 三池容量校验为访客原生 `PlayerUnit` 装备任意英雄武器与派生集（零改动复用 `guest-staff.hpp`）。
- `rom.data.h2t_guest_equip_staff(seat, load, publication, unitId, linkedNames) -> string`：法杖默认集快捷接口（零改动复用 `guest-staff.hpp`）。
- `rom.data.h2t_saved_games_redirect() -> table`：读回已知文件夹重定向诊断状态。
