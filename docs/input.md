# 玩家输入

在仓库根目录运行以下命令。使用可重建的一席采样器时，先在 `status` 的 `bodies` 行确认该席字段的输入状态为 `ready`（每席同一格式，`dev/status.lua`）。第一条输入提交移动和 Attack2，看到对应 `appliedSeq` 后单独提交显式零。构建与启动条件见[一席原版输入采样器](../native/host-input/README.md)。

```powershell
.\tools\h2t.ps1 help
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 -0.5 0 Attack2
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 0 0
```

`input <seat> <moveX> <moveY> [action ...]` 每次提交一份完整的状态。席位必须已连接，轴值范围为 `[-1,1]`，动作名区分大小写，省略动作即提交零掩码。PowerShell 确认排队，`OK input 1` 表示原生提交端收件，`appliedSeq` 表示最近完整原版采样批次采用的序号。一个批次只采用当时最新的有效状态，同批排队的按下与松开可能只采到松开。

每个已绑定的席位支持移动两轴、`Attack1`、`Attack2`、瞄准方向（见下文“出招方向”）和显式零。每份输入的租约上限为 500 毫秒。`input` 使用名册中的逻辑席号；例如会话容量至少为五时，脚本可只声明 `name 5 Fifth` 并向 5 号席发送移动，2–4 号席保持空缺。用 `status` 查看该席的实际角色 ID、就绪状态和回执。加载器可分配的物理通道数与会话容量分别计算。未取得原生通道的席位会显示原因。 首席还可提交 `Use`。加载器在提交和原版采样时核对 model-2 的实际 Use 映射，右肩键由原版判定可交互目标。访客的席号由连接分配，见[网络](network.md)。

访客首次绑定到本房的 Unit 后，适配器用原版 `EquipWeapon` 装备默认法杖和关联武器。该席的 `staff=equipped` 表示六个原生武器实例均已从该角色的武器库读回。换房后对新 Unit 执行同一流程。同房重连复用已装备的角色。若加载器缺少装备接口或原版武器池容量不足，状态会显示原因，移动和显式零仍可使用。

安装版 `PlayerWeapons.sjson` 将法杖普攻 `WeaponStaffSwing` 绑定到 `Attack2`。可通过普通 `input <席号> 0 0 Attack2` 提交，原版采样后再发 `input <席号> 0 0` 释放。是否实际出招取决于原版蓄力和动作条件。`WeaponStaffBall` 的控制为 `Attack3`，当前原生输入适配器尚未接入该键。

协议 V1 的唯一运行时动作表是 [src/protocol/actions.lua](../src/protocol/actions.lua)。位值依次为 `Attack1=1`、`Attack2=2`、`Attack3=4`、`Rush=8`、`Use=16`、`Shout=32`、`Select=64`、`Cancel=128`。这些名字在 Steam v1.143476 安装目录的 `Content/Scripts/MetaUpgradeCardUpgradeScreenLogic.lua` 中作为控制名出现。访客本机读回数字方向和 `Attack1`、`Attack2`、`Attack3`、`Rush`、`Use`、`Shout`（含两次采样之间的按下边沿）；瞄准轴为零。支持情况见下文“支持矩阵”。

### 支持矩阵（pred2，2026-12-02）

| 输入 | 协议 | CLI（`trio input`、`own-input.txt`、`h2t.ps1 input`） | 真实设备（访客 `ReadLocalInput`） | 原生采样器（v0.0.2 加载器） | 本地预测 |
| --- | --- | --- | --- | --- | --- |
| 移动 | `moveX/moveY` ∈ [-1,1] | 模拟量 | 数字量八方向（原版 Lua 只有 `IsControlDown`，读不到摇杆模拟量） | 模拟量 | 本地英雄由设备/虚拟手柄直接驱动 |
| 瞄准 | `aimX/aimY` | `aim <角度>` | 无（读不到右摇杆，`UseMouse=false` 后光标不进原版，见下） | 按 D044 先转朝向，采样器瞄准轴为 0 | 同权威（`Aim.prepare`） |
| `Attack1`、`Attack2` | 位 1、2 | 支持，含短按 | 支持，含短按（每帧采样边沿） | 首席与访客席都支持 | 执行 |
| `Use` | 位 16 | 支持 | 支持 | 只有首席采样器 | 本地交互被门禁拒绝 |
| `Attack3`、`Rush`、`Shout` | 位 4、8、32 | 支持（名字或掩码） | 读取并发送 | **不支持**：`encode` 只映射 1、2、16（`native/host-input/active-sample-core.hpp`）；访客席只收 1、2 | **不执行**：本地虚拟手柄不提交这些位；真实设备的这些控制由原版 `ToggleCombatControl(..., false, "H2TNativeInput")` 关掉，避免与权威分叉 |

权威收到原生不支持的位：从样本中去掉，按名字计数，移动和其他键照常提交；状态行 `inputEdges seat=<席> ... unsupported=Rush:3,Attack3:1`。访客本地虚拟手柄同样去掉并计数（`ownActions ... padUnsupported=`）。原生加载器补上 `Attack3/Rush/Shout` 的原版按键序号、重建 `d3d12.dll` 并更新 `dual prepare` 钉死的哈希是另一个任务（nativeinput，lead 2026-12-02 决定）；之后只需改 `Actions.NATIVE_FIRST/NATIVE_SECONDARY` 与 `UNSUPPORTED_CONTROLS`。真实设备的模拟量与瞄准同样需要原生读回（采样器已经读到原版手柄轴）。

### 短按（审计 B #2）

输入帧 20 Hz，原版采样批次每帧一次且只采用最新样本，所以两次采样之间的按下—松开以前会整个丢掉（本地英雄却已出招）。现在：

- **客户端**：真实设备每个绘制帧读一次控制（`Game:SampleLocalControls`，`client/guest.lua`），累计按下边沿；CLI 脚本在两次采样之间经过的每一段（可短于 50 ms，`trio input <席> script x,y,Rush,0.01 ...`）同样累计。下一帧带上 `taps`（每个动作位的按下次数，见[协议](view-protocol.md)“输入帧的按下边沿”）。本地 ImGui 菜单打开期间的按下丢弃。
- **权威**（`src/authority/input_edges.lua`，`Server:step`）：把每帧按 `taps` 展开成依次的按键状态（例如“按下再松开”= 先一个按下态、再一个松开态），每步只提交一个；按键与上一次提交不同时，等原生回执显示上一次已被原版采样再提交下一个（D079：只有回执放行；等待超过 `Edges.WAIT` = 0.5 s 时计一次 `timeouts`，继续等，不当作已采样。另一个放行信号是采样器自己的重置（lead，flaky）：原生回执序号回退（采样器重启、换图）或采样器重建（`Edges.reset`）时，排队中的中间状态视为过期丢弃（计 `expired`），保留最新一帧，结束等待，计一次 `resets`；没有时间判据）；按键相同的连续帧合并成最新一帧（移动不受影响）。代价：每个额外的按键状态占一个 50 ms 的服务器步。
- **访客本地虚拟手柄**（CLI 驱动本地英雄时）走同一个队列，用本地手柄的回执，所以本地与权威看到同样的按下。
- 读回：权威 `status.txt` `inputEdges seat=<席> frames= taps= presses= expanded= collapsed= submitted= waits= timeouts= resets= expired= dropped= unsupported=`；访客 `ownActions run= local=<武器:次数> authority=<武器:次数> match= presence= actions= snaps= padTaps= padExpanded= padWaits= padResets= padUnsupported=`（`local` 为本地原版 `WeaponsFiredRecord` 的增量，`authority` 为快照中本席英雄 `act.ph = fire` 的次数；`match` = 各武器 min/max 次数之和的比，`presence` = 两边都出过的武器 / 任一边出过的武器）。实机（pred2 run2）：权威每次按下报 2 次 `fire`（`act` 不同 `t0`），本地原版计数为 1，所以 `match` 偏低，按武器的 `presence` 更能反映是否同一动作；访客席按 `Attack1` 时本地英雄施法（`WeaponCast`），权威的访客席单位只有原生默认法杖六件（`guest-staff.hpp`，无 `WeaponCast`），不出招，这是原生装备限制，不在本任务。
- 离线：`tests/input_edges.lua`、`tests/local_input.lua`。

### 出招方向（D044）

朝向是权威状态（snap2 英雄 `a`），瞄准是输入。原版英雄武器朝英雄当前朝向出招；原版配置项 `UseMouse` 为真时，原版让英雄朝**系统光标**（玩家桌面上的鼠标）出招（`WeaponLogic.lua`、`SpellLogic.lua`），为假时朝向跟随移动摇杆。H2T 以 `/AllowControlHotSwap=false` 启动，原版不再按最后使用的设备切换它。所以：

- **控制模式**：H2T 会话中两个进程都在内存里固定 `UseMouse=false`（`src/hack/aim.lua` `Aim.enforce`；权威每次 `UpdateInputOwner`，访客视图每次 `UpdateLocalPad`），被改回时立即重设并计数。原版因此不再读系统光标。只调用原版 `SetConfigOption` + `UpdateConfigOptionCache`，不写设置文件（原版脚本里没有保存配置的调用；真实 `GlobalSettingsWin.sjson` 的哈希在运行前后和正常关闭后都不变，见[两席自动打怪](bots.md)“实机记录：D044”）。访客门禁只放行这一个值（`UseMouse=false`，计入 `gateConfig runtime=UseMouse:n`），`UseMouse=true` 仍按玩家设置拒绝。读回：权威 `status.txt`、访客 `view-status.txt` 的 `aimMode useMouse=… useMouseBefore=… sets=… failures=… faced=…`。
- **瞄准是输入帧的值**：`aimX/aimY` 是世界方向（与 `moveX/moveY` 同一坐标：x 向右、y 向下），两者都为零表示没有瞄准；非零时长度至少 0.05（`Messages.validAim`），按方向归一化。角度用原版坐标（0° 向右、90° 向屏幕上方，与 `GetAngle`、弹体 `Angle` 相同）。没有新增字段：协议里早有这两个轴，只是以前采样器拒绝非零值。
- **权威按瞄准设朝向**：一个按着攻击键（`Attack1/2/3`）且带瞄准的帧，在交给原生采样器之前，先用原版 `SetAngle` + `SetGoalAngle{CompleteAngle=true}` 把该席单位转向瞄准方向（`Game:FaceUnit`，只作用于这个席的单位：首席是 `CurrentRun.Hero`，访客席是它的绑定 Unit），同时把交给采样器的摇杆换成瞄准方向（`Aim.STICK`：原版法杖 `SetCompleteAngleOnFire` 在出招时按摇杆转向，挥击期间 `BlockMoveInput` 不位移，所以摇杆只决定方向）。原生采样器收到的瞄准轴仍为零，继续拒绝非零瞄准轴。没有攻击键时瞄准不动朝向，移动照常。
- **没有瞄准**（手柄样本、CLI 不带 `aim`）：按原版手柄规则，朝向跟随移动摇杆，原版法杖自动锁定（`AutoLock`）在朝向的扇区内选目标。
- **本席预测**：访客本地英雄经同一个 `HostInput.submit` 走同样的处理，所以本地与权威对同一帧给出同一朝向；对账把朝向纳入，见[访客视图 v2](guest-view.md)“本席预测”。
- **CLI**：`h2t.ps1 input <席> <x> <y> [动作…] aim <角度>`（`client/input.lua`），`trio input <席> <x> <y> [seconds] [Attack1|Attack2] aim <角度>`（`own-input.txt` 段的第 5 列）。
- **真实键鼠玩家**（未实现，方案）：客户端（play）把光标相对本地英雄的方向（原版 `GetCursorWorldLocation` 减去英雄位置）换算成同一个 `aimX/aimY`，按攻击时随输入帧发送；首席同理在本机提交前换算。这样光标只经过“输入帧”这一条路径。见下文“屏蔽鼠标”。

### 屏蔽鼠标（调查，D044）

目标：H2T 会话中，鼠标移动和点击都不改变英雄朝向、不触发攻击；英雄只接受输入帧（移动向量、按键位、瞄准）。

| 手段 | 层 | 结论 |
| --- | --- | --- |
| `UseMouse=false`（内存） | 原版配置项，Lua 可设 | **已实现**。去掉“朝光标出招”和法术/匕首的光标分支（`WeaponLogic.lua:126,493`、`SpellLogic.lua:1865,1953`），所以**鼠标移动**不再影响朝向。不能去掉鼠标按键到动作的映射：映射在引擎里。 |
| `MouseTetherEnabled`、`ZeroMouseTether` | 原版配置项 | 只影响镜头跟随鼠标的牵引，与出招无关。原版界面脚本会把 `ZeroMouseTether` 设来设去（门禁已作为运行时项放行）。没有改。 |
| `GamepadCursorControl`、`ForceHideCursor/ForceShowCursor` | 原版配置项/界面 | 只影响菜单光标与光标显示，不影响鼠标按键映射。没有改。 |
| 原版 Lua 按键绑定 | Lua | 不可行。安装版脚本里没有任何绑定/重映射函数（没有 `Bind`/`Remap`/`KeyMap` 类调用），按键表由引擎 `Controls::LoadKeyMappings`、`RemappableControl::SetupScheme` 管理，不暴露给 Lua。Lua 能读的只有 `IsControlDown`（控制，不分设备）。 |
| 窗口层（不让游戏窗口收到鼠标消息） | Win32 窗口样式 | **测试工具已实现**（`dual start` 默认，`docs/dual-instance.md`“鼠标穿透”）：两个游戏窗口加 `WS_EX_TRANSPARENT \| WS_EX_LAYERED \| WS_EX_NOACTIVATE`，只改样式位。系统命中测试跳过窗口，鼠标消息落到下层窗口，点击也不激活游戏。下面的调查表明零售版的鼠标只经窗口消息进入，没有漏网路径。代价：Hell2Modding 的 ImGui 窗口也点不到了（测试包里用 CLI 代替）。发行模组没有采用：真实玩家需要用鼠标操作自己的窗口。 |
| 原生（加载器钩子） | C++ | 可行，需 lead 同意，只评估，见下。 |

#### 鼠标会不会绕过窗口消息（反汇编证据）

依据 Steam v1.143476 零售文件与 v0.0.2 加载器，用 capstone 反汇编，RVA 相对各自映像基址。

- **`Hades2.exe` 自己建窗口、自己收鼠标消息。** `RegisterClassW`（`0x1AC4C`）、`CreateWindowExW`（`0x1AF03`）、`PeekMessageA` 消息循环。它从 `user32` 导入的输入相关函数只有 `SetCapture`/`ReleaseCapture`、`ClipCursor`、`SetCursorPos`、`GetKeyState`。两处 `GetKeyState` 读的是 `VK_LSHIFT`（`0x2F3DC3: mov ecx, 0xA0`）和相邻的 Shift 键。没有导入 `GetAsyncKeyState`、`GetCursorPos`、`RegisterRawInputDevices`、`GetRawInputData`、`SetWindowsHookEx`；整个文件里也没有这些名字的 ASCII/UTF-16 字符串，所以也不是用 `GetProcAddress` 动态取的。
- **SDL2 只用于手柄，没有视频子系统。** `SDL2.dll` 版本 2.32.6。`Hades2.exe` 从它导入的函数是 `SDL_Init`、`SDL_PollEvent`、`SDL_EventState`、`SDL_SetHint`、`SDL_GameController*`/`SDL_Joystick*` 和错误、日志、版本、文件类辅助函数，没有 `SDL_CreateWindow` 或任何鼠标函数。`SDL_Init` 的参数是 `0x2200` 或 `0x3200`（`0x2F1E8F`/`0x2F1E94`，`GAMECONTROLLER|JOYSTICK`，另一种再加 `HAPTIC`），没有 `SDL_INIT_VIDEO`（0x20）。SDL 的鼠标代码都属于 Windows 视频驱动，并且只对 SDL 自己建的窗口工作，所以下面这些路径在 Hades II 里不会运行。即使运行，也不构成漏网：
  - 鼠标原始输入（`0xF0170`，相对鼠标模式的 `ToggleRawInput`）：`RAWINPUTDEVICE` 为 `UsagePage=1 Usage=2 dwFlags=0 hwndTarget=NULL`（`mov qword [rsp+0x20], 0x20001`；关闭时 `dwFlags=1`，即 `RIDEV_REMOVE`），**没有 `RIDEV_INPUTSINK`**，窗口不在前台时收不到。
  - `GetAsyncKeyState` 的三组调用：`0xE8820` 读 VK 1/2/4/5/6，只在按键**未按下**时补发“松开”；`0xE92D0` 先比较 `GetForegroundWindow()` 与窗口，只在窗口刚成为前台时同步按键状态；`0xE9530`（鼠标捕获更新）要求 SDL 键盘焦点窗口存在并带 `SDL_WINDOW_MOUSE_CAPTURE`（`test dword [rax+0x40], 0x4000`）。`0xF0640` 是 `SDL_GetGlobalMouseState` 的后端，Hades II 没有导入它。
  - `SetWindowsHookExW`（`0xF4AEA`）的 idHook 是 13，即 `WH_KEYBOARD_LL`，用于键盘抓取，**不是鼠标钩子**（`WH_MOUSE_LL` 是 14）。
  - 唯一带 `RIDEV_INPUTSINK` 的注册在手柄驱动里（`0x52C30`）：`UsagePage=1 Usage=5`（Game Pad），`dwFlags=0x2100`（`RIDEV_INPUTSINK|RIDEV_DEVNOTIFY`）。它接收的是实体手柄，不是鼠标：插着实体手柄时，两个实例在后台都会读到它，这与鼠标无关，测试中不接手柄。
- **加载器 `d3d12.dll`（Hell2Modding）**：只导入 `GetCursorPos`、`GetForegroundWindow`、`SetWindowLongPtrW`，没有异步按键、原始输入或钩子。`0x560BAA` 先取 `GetForegroundWindow`，再在 `0x560C0E` 调 `GetCursorPos`，是 ImGui Win32 后端只在窗口在前台时更新光标位置的写法；点击经它挂接的窗口过程，穿透后收不到。

结论：零售版的鼠标点击和移动只经窗口消息进入游戏，窗口级穿透之后没有漏网路径。剩下的是前台问题：游戏窗口启动时可能是前台，此时 ImGui 会跟随光标位置（只影响悬停显示），键盘也会进入游戏；用户在别处点一下前台就转走，`WS_EX_NOACTIVATE` 保证它不会因鼠标再回来。这一项和“请用户在窗口上点击和移动鼠标，确认游戏不受影响”一起留给用户最后人工确认。

所以 Lua 层能做到的是：鼠标**移动**不影响出招方向。鼠标**点击**仍会经引擎的按键映射成为 `Attack` 等控制（未实机确认，按引擎结构判断；留给用户最后人工确认“点鼠标是否出招”）。模组的 ImGui 窗口不经原版 `UseMouse`：Hell2Modding 的 ImGui 在它挂接的窗口过程里取鼠标（按 Hell2Modding 的结构判断；本任务的实机没有点击它们，留给用户最后确认）。

原生评估（Steam v1.143476，`Hades2.pdb` 公共符号，RVA 相对 `Hades2.exe` 映像基址）：

- 鼠标按键状态：`sgg::MouseHandler::IsButtonDown` `0x139960`、`WasButtonPressed` `0x1399D0`、`GetCurrentState` `0x139A50`、`GetPreviousState` `0x139AF0`、`GetPressedButtons` `0x139B90`；`InputHandler::IsLeftOrRightMouseButtonDown` `0x138910`、`WasAnyMouseButtonPressed` `0x138320`、`WasMouseButtonReleased` `0x1382A0`、`HandleCursor` `0x137AF0`、`HandleInput` `0x136CB0`。
- 控制到按键的映射：`RemappableControl::SetupScheme(name, MouseButtonId)` `0x13A0E0`（另有带 `GamepadButtonId` 的重载 `0x13A160`）、`Controls::LoadKeyMappings` `0x132D70`、`InputHandler::OverrideControlState` `0x137E30`。
- 两种做法：(1) 钩 `MouseHandler::GetCurrentState/GetPreviousState/IsButtonDown`，H2T 会话中对左/右键返回“未按下”——最简单，但原版菜单的鼠标点击也一起失效（GUI 组件 `OnMouseButtonPress` 走同一个 `MouseHandler`）；(2) 会话开始时在内存里把战斗类控制（`Attack`、`Special`、`Cast`、`Rush` 等）的 `RemappableControl` 鼠标键改成“无”，结束时恢复——只影响战斗，菜单照常，也不落盘（不调用 `Controls::SaveControls`）。推荐 (2)。
- 代价：钩子在加载器里（`native/host-input` + `../h2t-input-loader`，见 `native/host-input/README.md`），要重建 `d3d12.dll`、更新 `dual prepare` 钉死的加载器哈希，并按现有做法核对 EXE/PDB 哈希；`RemappableControl` 的内存布局（鼠标键字段偏移）需要先逆向确认。估计 1–2 天（含实机验证）。ImGui 窗口按上述结构也不受影响（未实机确认）。

**`Use`（P3，每席相同）**：任何席位的输入帧里按下 `Use`（上升沿）都是该席的交互 `Game:SeatUse(seat)`：在够得着的范围内（物件的 `InteractDistance`，没有时 200）取最近的一个——本席的祝福份额（与 `reward take` 同一函数）或可用的出口（发起/加入出门投票，与 `exit start` 同一函数）。`Use` 不交给原生采样器。NPC 对话等其他交互归 P5/P7。

客户端通过 `Input.frame` 构造同一种状态。权威按连接检查席位，拒绝未知位、额外字段及重复或倒序序号，再用自己的 tick 提交给 `Engine.PushInput`。本地 `input` 和 `play` 也经 `Input.frame` 提交给该引擎入口。同一席位的本地序号在两种命令间连续。播放文件继续使用 `席位 moveX moveY 秒数` 与可选的 `name 席位 名字`，格式错误或轴值越界的播放行会被跳过。

访客（play 客户端）也用同一个一席采样器驱动访客本地原版英雄（本席预测体）：`trio input` 写入的 `own-input.txt` 样本先交给本地虚拟手柄，由原版采样批次采用，同一样本带 `seq` 发给权威。没有会话时采样器的 owner 是本地 `CurrentRun.Hero`，见[访客视图 v2](guest-view.md)“本席预测”。
