# 玩家输入

在仓库根目录运行以下命令。使用可重建的原版输入采样器时，先在 `status` 的 `bodies` 行确认该席字段的输入状态为 `ready`（每席同一格式，`dev/status.lua`）。第一条输入提交移动和动作键，看到对应 `appliedSeq` 后单独提交显式零。构建与启动条件见[原版席位输入采样器](../native/host-input/README.md)。

```powershell
.\tools\h2t.ps1 help
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 -0.5 0 Attack2
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 0 0
```

`input <seat> <moveX> <moveY> [action ...]` 每次提交一份完整的状态。席位必须已连接，轴值范围为 `[-1,1]`，动作名区分大小写，省略动作即提交零掩码。PowerShell 确认排队，`OK input 1` 表示原生提交端收件，`appliedSeq` 表示最近完整原版采样批次采用的序号。一个批次只采用当时最新的有效状态，同批排队的按下与松开由 `input_edges` 逐批次展开。

每个已绑定的席位（首席与所有访客席一致，D049）均支持移动两轴（连续模拟量）、`Attack1`（法阵）、`Attack2`（普攻）、`Attack3`（特技）、`Rush`（冲刺/奔跑）、`Use`（每席 Lua 交互 `Game:SeatUse`）、`Shout`（月神咒术）、瞄准方向（见下文“出招方向”）和显式零。每份输入的租约上限为 500 毫秒。`input` 使用名册中的逻辑席号；例如会话容量至少为五时，脚本可只声明 `name 5 Fifth` 并向 5 号席发送输入，2–4 号席保持空缺。用 `status` 查看该席的实际角色 ID、就绪状态和回执。加载器可分配的物理通道数与会话容量分别计算；未取得原生通道的席位会显示原因。访客的席号由连接分配，见[网络](network.md)。

### 访客席任意主武器与每席武器状态（D058-4）

访客绑定到本房的原生 Unit 后，`Game:EquipGuestWeapon`（`src/hack/seat_bind.lua`）经 `rom.data.h2t_guest_equip_weapon`（`native/host-input/guest-staff.hpp`）为该席装备完整英雄武器库：

- 基础英雄武器：`WeaponBlink`、`WeaponCast`、`WeaponCastArm`、`WeaponSprint`（使访客席原生支持 `Rush` 冲刺/奔跑与 `Attack1` 施法）。
- 本席主武器：六把原版主武器中的任意一把（`WeaponStaffSwing`、`WeaponAxe`、`WeaponDagger`、`WeaponTorch`、`WeaponLob`、`WeaponSuit`）、对应 `SecondaryWeapon` 及 `WeaponSets.HeroWeaponSets[primary]` 全部衍生武器，外加已持有月神咒术特质的 `PreEquipWeapons`（如 `WeaponSpellLaser`）。
- 开局与闭包持久化：新开一局创建访客席英雄（`EnsureGuestActor` -> `SeatContext.createSeatHero`）时自动读取该席个人分区的 `GameState.PrimaryWeaponName`；玩家携带闭包进出（D088，`Game:AdoptClosure`）或经 CLI `trio weapon <seat> <WeaponName>` 切换主武器时，先安全卸载旧主武器集（强制 `UnloadPackages = false`，不卸载其他席仍在使用的资源包），再按固定顺序核对三个引擎武器池（`BlinkWeapon::POOL` `0x5509C0`、`GunWeapon::POOL` `0x550A80`、`RamWeapon::POOL` `0x550B40`）的空闲槽位后装备新武器集，并在本席上下文内更新每席独立的 `MapState.EquippedWeapons`（`src/hack/seat_fields.lua`）。

协议 V1 的唯一运行时动作表是 [src/protocol/actions.lua](../src/protocol/actions.lua)。位值依次为 `Attack1=1`、`Attack2=2`、`Attack3=4`、`Rush=8`、`Use=16`、`Shout=32`、`Select=64`、`Cancel=128`。这些名字在 Steam v1.143476 安装目录的 `Content/Scripts/MetaUpgradeCardUpgradeScreenLogic.lua` 中作为控制名出现。支持情况见下文“支持矩阵”。

### 支持矩阵（nativeinput，2026-12-02）

| 输入 | 协议 | CLI（`trio input`、`own-input.txt`、`h2t.ps1 input`） | 真实设备（访客 `ReadLocalInput`） | 原生采样器（nativeinput 加载器） | 本地预测 |
| --- | --- | --- | --- | --- | --- |
| 移动 | `moveX/moveY` ∈ [-1,1] | 模拟量 | 实体手柄左摇杆连续模拟量（径向死区判零，不重缩放）；键鼠数字八方向 | 模拟量 | 本地英雄由实体设备或虚拟手柄直接驱动 |
| 瞄准 | `aimX/aimY` | `aim <角度>` | 实体手柄右摇杆方向；或前台非穿透窗口下的鼠标世界方向（相对本地英雄归一化） | 按 D044 先转朝向，采样器瞄准轴为 0 | 同权威（本地攻击时同步 `FaceUnit`，CLI 走 `Aim.prepare`） |
| `Attack1`、`Attack2`、`Attack3` | 位 1、2、4 | 支持，含短按 | 支持，含短按（每帧采样键盘/鼠标/实体手柄边沿） | 首席与所有访客席均支持（SDL B / X / Y） | 执行（不再屏蔽 `Attack3`） |
| `Rush` | 位 8 | 支持，含短按 | 支持，含短按 | 首席与所有访客席均支持（SDL A） | 执行（不再屏蔽 `Rush`） |
| `Shout` | 位 32 | 支持，含短按 | 支持，含短按 | 首席与所有访客席均支持（SDL Right Trigger 轴 `axes[5]=32767`） | 执行（不再屏蔽 `Shout`） |
| `Use` | 位 16 | 支持 | 支持 | 首席与所有访客席均由 Lua `Game:SeatUse` 执行本席交互 | 本地交互被门禁拒绝，由权威结算 |
| `Select`、`Cancel` | 位 64、128 | 菜单控制，采样器剥离并计数 | 不作为战斗输入读取 | 不进入战斗采样器（`unsupported` 计数） | 不执行 |

权威与访客本地虚拟手柄对全部六个游戏内动作（`Attack1..3`、`Rush`、`Use`、`Shout`）均不再产生 `unsupported` 剥离（正常战斗中 `unsupported=none`、`padUnsupported=none`）；仅当收到菜单控制位（`Select`/`Cancel`）时按名字剥离并计入 `unsupported`。`Part.UNSUPPORTED_CONTROLS` 现为空表，热加载时若当前房间残留旧版 `H2TNativeInput` 控制锁会自动解除。

### 短按（审计 B #2）

输入帧 20 Hz，原版采样批次每帧一次且只采用最新样本，所以两次采样之间的按下—松开需要边沿保持：

- **客户端**：真实设备每个绘制帧读一次控制与实体手柄按钮（`Game:SampleLocalControls`，`client/guest.lua`），累计按下边沿；CLI 脚本在两次采样之间经过的每一段（可短于 50 ms，`trio input <席> script x,y,Rush,0.01 ...`）同样累计。下一帧带上 `taps`（每个动作位的按下次数，见[协议](view-protocol.md)“输入帧的按下边沿”）。本地 ImGui 菜单打开期间的按下丢弃。
- **权威**（`src/authority/input_edges.lua`，`Server:step`）：把每帧按 `taps` 展开成依次的按键状态（例如“按下再松开”= 先一个按下态、再一个松开态），每步只提交一个；按键与上一次提交不同时，等原生回执显示上一次已被原版采样再提交下一个（D079：只有回执或采样器重置放行，没有时间判据）；按键相同的连续帧合并成最新一帧（移动不受影响）。
- **访客本地虚拟手柄**（CLI 驱动本地英雄时）走同一个队列，用本地手柄的回执，所以本地与权威看到同样的按下（含短按 `Rush`、`Attack3`、`Shout`）。
- 读回：权威 `status.txt` `inputEdges seat=<席> frames= taps= presses= expanded= collapsed= submitted= waits= timeouts= resets= expired= dropped= unsupported=`；访客 `ownActions run= local=<武器:次数> authority=<武器:次数> match= presence= actions= snaps= padTaps= padExpanded= padWaits= padResets= padUnsupported=`。访客席现已原生装备 `WeaponCast`、`WeaponBlink`、`WeaponSprint` 与本席主武器全集，`Attack1`、`Attack2`、`Attack3`、`Rush` 与 `Shout` 在权威与本地两端一致触发。
- 离线与单测：`tests/native_input_core.cpp`、`tests/input_edges.lua`、`tests/local_input.lua`、`tests/read_actors.lua`。

### 出招方向与本地真实设备读回（D044）

朝向是权威状态（snap2 英雄 `a`），瞄准是输入。原版配置项 `UseMouse` 为真时，原版让英雄直接朝**系统光标**出招（`WeaponLogic.lua`、`SpellLogic.lua`），为假时朝向跟随移动摇杆。H2T 以 `/AllowControlHotSwap=false` 启动，并在内存里固定 `UseMouse=false`（`src/hack/aim.lua` `Aim.enforce`）：

- **控制模式**：H2T 会话中两个进程都在内存里固定 `UseMouse=false`，被改回时立即重设并计数。只调用原版 `SetConfigOption` + `UpdateConfigOptionCache`，不写设置文件。访客门禁只放行 `UseMouse=false`。读回：`aimMode useMouse=… useMouseBefore=… sets=… failures=… faced=…`。
- **真实设备模拟量与瞄准读回（`rom.data.h2t_local_device`）**：
  - **实体手柄**：加载器遍历 SDL 控制器槽位，跳过采样器自己创建的虚拟手柄（`SDL_JoystickIsVirtual`），读取第一支已连接实体手柄的左摇杆两轴与右摇杆两轴（`SDL_GameControllerGetAxis`），按引擎自己的 `DeadZone`（`0x837E0C`，默认 `0.2`，纯径向阈值 `x^2 + y^2 < dz^2` 判零、不重缩放）过滤后传给 `ReadLocalInput`，确保访客到权威整条链路不会因二次死区重缩放吃掉刚过死区的微推摇杆。右摇杆有效时归一化为 `aimX/aimY`。
  - **真实键鼠玩家**：因为内存固定了 `UseMouse=false`，原版 `Cursor::HandleInput`（RVA `0x1347D5`）不再更新 `Cursor` 世界坐标缓存；加载器改为仅当本实例窗口处于前台（`GetForegroundWindow() == hwnd`）且未设 `WS_EX_TRANSPARENT` 穿透样式时，从引擎 `MouseHandler`（`*(InputSystem+0x08)+0xBC/+0xC4`）读取客户区光标坐标，并调用引擎 `Camera::ScreenToWorldParallax`（RVA `0x2B86C0`，相机单例 `0x837558`）换算为精确世界坐标 `cursorWorldX/cursorWorldY`。`Game:ReadLocalInput` 将光标相对本地英雄的位移归一化为 `aimX/aimY`，并在攻击键按下或短按边沿触发时调用 `Game:FaceUnit` 同步本地预测体朝向，随输入帧发往权威。
- **权威按瞄准设朝向**：一个按着攻击键（`Attack1/2/3`）且带瞄准的帧，在交给原生采样器之前，先用原版 `SetAngle` + `SetGoalAngle{CompleteAngle=true}` 把该席单位转向瞄准方向（`Game:FaceUnit`），同时把交给采样器的摇杆换成瞄准方向（`Aim.STICK`）。没有攻击键时瞄准不动朝向，移动照常。
- **CLI**：`h2t.ps1 input <席> <x> <y> [动作…] aim <角度>`（`client/input.lua`），`trio input <席> <x> <y> [seconds] [Attack1|Attack2|Attack3|Rush|Use|Shout] aim <角度>`。

### 屏蔽鼠标（调查与二进制核实，D044）

目标：H2T 会话中，后台/测试窗口不受桌面鼠标干扰；前台游玩窗口的光标与点击全部收敛到标准输入帧（移动向量、按键位、瞄准）。

| 手段 | 层 | 结论 |
| --- | --- | --- |
| `UseMouse=false`（内存） | 原版配置项，Lua 可设 | **已实现**。去掉原版脚本直接读取系统光标转向的分支（`WeaponLogic.lua:126,493`、`SpellLogic.lua:1865,1953`）；前台键鼠玩家的瞄准改由 `h2t_local_device` 经输入帧 `aimX/aimY` 统一传递。 |
| `MouseTetherEnabled`、`ZeroMouseTether`、`GamepadCursorControl` | 原版配置项 | 只影响镜头牵引与菜单光标显示，与战斗出招映射无关。 |
| 窗口层（不让游戏窗口收到鼠标消息） | Win32 窗口样式 | **测试工具已实现**（`dual/trio start` 默认，`WS_EX_TRANSPARENT \| WS_EX_LAYERED \| WS_EX_NOACTIVATE`），系统命中测试跳过窗口，且 `h2t_local_device` 检测到 `WS_EX_TRANSPARENT` 时强制 `mouseActive=false`。 |
| 原生 `RemappableControl` 鼠标键字段评估 | C++ 二进制逆向 | **已完成偏移核实与取舍结论**（见下）：不改写游玩客户端的 `+0xd8`，保留键鼠玩家的左/右键控制采样。 |

#### 鼠标消息路径与 `RemappableControl` 内存布局核实

依据 Steam v1.143476 零售文件与 `Hades2.pdb` 公共符号，用 capstone 反汇编核实（RVA 相对 `Hades2.exe` 映像基址）：

- **窗口消息唯一性**：`Hades2.exe` 自建窗口并通过 `PeekMessageA` 接收鼠标消息，未导入 `GetAsyncKeyState`、`GetCursorPos`、`RegisterRawInputDevices`、`SetWindowsHookEx`；`SDL2.dll` 仅以 `GAMECONTROLLER|JOYSTICK`（无 `SDL_INIT_VIDEO`）初始化手柄子系统。因此窗口层 `WS_EX_TRANSPARENT` 穿透后无任何后台鼠标漏网路径。
- **`RemappableControl` 鼠标键字段精确布局**：
  - `InputHandler::GetState`（`0x138000`）：在 `0x138088` 读取 `int32_t mouse_btn = *(control + 0xd8)`；当 `mouse_btn != -1` 时调用 `MouseHandler::IsButtonDown(mouse_btn)`，将鼠标按键状态合入该 `RemappableControl` 的按下判定（Lua `IsControlDown` 的底层来源）。
  - `RemappableControl::SetDefaults`（`0x139F71`）：读取默认鼠标键 `*(this + 0xdc)` 并写回活动鼠标键 `*(this + 0xd8)`（无鼠标绑定时两者均为 `-1`）。
  - **为何不在游玩客户端将战斗控制的 `+0xd8` 置为 `-1`**：在 `play` 客户端上，真实键鼠玩家正是依靠左键/右键点击使引擎 `RemappableControl` 置位，再由 `Game:SampleLocalControls` / `Game:ReadLocalInput` 经 `IsControlDown` 采入输入帧的 `buttons` 与 `taps`。若在游玩客户端清空 `+0xd8 = -1`，真实键鼠玩家点击鼠标左/右键将完全无法触发 `Attack2`/`Attack3`！而在无席位的专用 `serve` 权威进程或启用了 `WS_EX_TRANSPARENT` 的同机多开测试窗口上，窗口本身不接收鼠标点击，配合 `UseMouse=false` 与 `h2t_local_device` 的前台非穿透门控（`GetForegroundWindow() == hwnd && !(exStyle & WS_EX_TRANSPARENT)`），已经完整消除了跨窗口鼠标串扰，同时完整保留了真实键鼠玩家在前台窗口下的移动、点击与光标瞄准体验。

**`Use`（P3，每席相同）**：任何席位的输入帧里按下 `Use`（上升沿）都是该席的交互 `Game:SeatUse(seat)`，`Use` 不交给原生采样器。
