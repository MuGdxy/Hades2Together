# 玩家输入

在仓库根目录运行以下命令。使用可重建的一席采样器时，先在 `status` 确认 `hostInput=ready`。第一条输入提交移动和 Attack2，看到对应 `appliedSeq` 后单独提交显式零。构建与启动条件见[一席原版输入采样器](../native/host-input/README.md)。

```powershell
.\tools\h2t.ps1 help
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 -0.5 0 Attack2
.\tools\h2t.ps1 status
.\tools\h2t.ps1 input 1 0 0
```

`input <seat> <moveX> <moveY> [action ...]` 每次提交一份完整的状态。席位必须已连接，轴值范围为 `[-1,1]`，动作名区分大小写，省略动作即提交零掩码。PowerShell 确认排队，`OK input 1` 表示原生提交端收件，`appliedSeq` 表示最近完整原版采样批次采用的序号。一个批次只采用当时最新的有效状态，同批排队的按下与松开可能只采到松开。

每个已绑定的席位支持移动两轴、`Attack1`、`Attack2` 和显式零，瞄准轴须为零。每份输入的租约上限为 500 毫秒。`input` 使用名册中的逻辑席号；例如会话容量至少为五时，脚本可只声明 `name 5 Fifth` 并向 5 号席发送移动，2–4 号席保持空缺。用 `status` 查看该席的实际角色 ID、就绪状态和回执。加载器可分配的物理通道数与会话容量分别计算。未取得原生通道的席位会显示原因。 首席还可提交 `Use`。加载器在提交和原版采样时核对 model-2 的实际 Use 映射，右肩键由原版判定可交互目标。独立玩家终端的席号由连接分配，见[四人运行说明](four-player-run.md)。

访客首次绑定到本房的 Unit 后，适配器用原版 `EquipWeapon` 装备默认法杖和关联武器。该席的 `staff=equipped` 表示六个原生武器实例均已从该角色的武器库读回。换房后对新 Unit 执行同一流程。同房重连复用已装备的角色。若加载器缺少装备接口或原版武器池容量不足，状态会显示原因，移动和显式零仍可使用。

安装版 `PlayerWeapons.sjson` 将法杖普攻 `WeaponStaffSwing` 绑定到 `Attack2`。可通过普通 `input <席号> 0 0 Attack2` 提交，原版采样后再发 `input <席号> 0 0` 释放。是否实际出招取决于原版蓄力和动作条件。`WeaponStaffBall` 的控制为 `Attack3`，当前原生输入适配器尚未接入该键。

协议 V1 的唯一运行时动作表是 [src/protocol/actions.lua](../src/protocol/actions.lua)。位值依次为 `Attack1=1`、`Attack2=2`、`Attack3=4`、`Rush=8`、`Use=16`、`Shout=32`、`Select=64`、`Cancel=128`。这些名字在 Steam v1.143476 安装目录的 `Content/Scripts/MetaUpgradeCardUpgradeScreenLogic.lua` 中作为控制名出现。本机读回采样数字方向、`Attack1`、`Attack2` 和 `Use`。瞄准轴及未采集的轴用零表示。

出招方向由原版决定，就是英雄的当前朝向。`aimX/aimY` 不进入原版：两个采样器都拒绝非零瞄准轴。原版配置项 `UseMouse` 为假时，朝向跟随移动摇杆；为真时，原版让英雄朝鼠标光标出招（`WeaponLogic.lua`、`SpellLogic.lua`）。H2T 以 `/AllowControlHotSwap=false` 启动，原版不再按最后使用的设备切换 `UseMouse`。所以首席用 `input 1 …` 驱动虚拟手柄时，如果 `UseMouse` 仍为真，就会一直朝光标方向出招。访客席在权威上只有手柄，按摇杆转向。真实首席用键鼠时朝鼠标出招是原版行为，不改。测试工具 `bots` 在 dual 中临时关掉 `UseMouse`，运行结束后恢复，见[两席自动打怪](bots.md)“出招方向”。

首席倒下时，已连接且存活的访客可走到出口或开门所需的奖励旁，按 `Use` 交互。权威选择 150 单位内最近的可用目标，出口仍由原版检查清怪、奖励和费用。玩家终端使用 `input 0 0 Use`，再发 `input 0 0` 松开。若拾取打开原版祝福菜单，按住上或下并按 `Use` 可移动一项，单按 `Use` 确认当前项。

客户端通过 `Input.frame` 构造同一种状态。权威按连接检查席位，拒绝未知位、额外字段及重复或倒序序号，再用自己的 tick 提交给 `Engine.PushInput`。本地 `input` 和 `play` 也经 `Input.frame` 提交给该引擎入口。同一席位的本地序号在两种命令间连续。播放文件继续使用 `席位 moveX moveY 秒数` 与可选的 `name 席位 名字`，格式错误或轴值越界的播放行会被跳过。

访客视图（`config.guestView`）的 play 客户端也用同一个一席采样器驱动访客本地原版英雄（本席预测体）：`h2t.ps1 view input|script` 的样本先交给本地虚拟手柄，由原版采样批次采用，同一样本带 `seq` 发给权威。没有会话时采样器的 owner 是本地 `CurrentRun.Hero`，见[访客视图 v2](guest-view.md)“本席预测”。
