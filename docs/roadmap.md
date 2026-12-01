# 开发路径

开发优先使用 CLI、Lua 热更新和游戏外的控制页。通过游戏内开发 GUI 的源码查找游戏 API，需要操作时在 CLI 提供入口。未解决的问题见 [当前卡点](blockers.md)。

测试在仓库根目录执行 `python tests/all.py`，离线 Lua 总套件是 `lua tests/run.lua`。这一套测试必须在每个阶段结束后仍然通过。

每个新增阶段随功能交付独立的 CLI 准备命令，直接建立本阶段前置条件，无需游玩或完成上一阶段。写明如何继续操作同一环境，以及权威如何读回就绪条件。准备环境和验证功能结果分别执行。当前命令见[独立开发场景](stage-setup.md)。

状态标记：已完成、部分完成、未开始。证据指向仓库内的文件或文档。

## 阶段 0：边界

已完成。

协议、席位、队伍、死亡、血量放大、祝福归属、权威循环和假世界可以不启动游戏就跑通。

- 离线可跑通：`tests/run.lua`、`src/hack/fake.lua`、`src/authority/`、`src/protocol/`、`src/net/`。
- 插件被 Hell2Modding 加载并挂钩子：`src/main.lua`、`src/hack/game.lua`。

## 阶段 1：本地开发控制与权威引擎适配

部分完成。目标是让权威进程将四个网络席位的输入交给对应的原生角色，并共同攻击同一个敌人。

### 里程碑 1：本地控制页

已完成。控制页由 `tools/h2t.ps1` 单独提供，地址是 `http://127.0.0.1:27779/`，用法见 [cli.md](cli.md)。

- 浏览器打开该地址能看到控制页和当前席位：`tools/control-web/`、[cli.md](cli.md)。
- 「加入假玩家」多出一个席位，刷新后还在：`tools/h2t.ps1 player add`、`status`。
- 离线测试通过：`tests/run.lua`。

### 里程碑 2：四个单位打同一只怪

部分完成。

- 权威进程中的 4 个英雄单位各接收对应客户端的操作：已完成。`BindHero`、`PushInput` 在 `src/hack/game.lua`，席 2–4 的原生输入见 `src/hack/guest_input.lua`，首席采样器见 `native/host-input/README.md`，实机结果见 [four-player-run.md](four-player-run.md)。
- 对同一个敌人 id 的伤害落在同一条血上：已完成。原生遭遇的敌人只有一条血，四席弹体命中记录见 [four-player-run.md](four-player-run.md)「实机结果」，`ReadActors` 见 `tests/read_actors.lua`。
- 敌人的目标列表里可以出现这 4 个单位：部分完成。倒地席位的目标过滤在 `src/hack/primary_down.lua`（`Down.target`）。接口 `SetAggroTargets` 没有在 `src/hack/game.lua` 实现，四席同为目标未单独验证。
- 镜头能框住存活的英雄：未开始。`SetCamera` 只有 `src/hack/fake.lua`。
- 新增的游戏调用只在 `src/hack/game.lua`：部分满足。席位相关钩子拆在 `src/hack/*.lua` 各模块，由 `game.lua` 装配，见 [modules.md](modules.md)。
- 离线测试通过：`tests/run.lua`。

## 阶段 2：独立客户端与权威进程

部分完成。

- 传输：已完成。一个 `serve` 加四个独立 `play` 进程在 localhost 通过 TCP 运行，输入归属、完整快照与裁决、拒绝规则、断开重连见 [network.md](network.md)，`tests/net_smoke.py`。
- 客户端呈现权威世界：未开始。访客目前是 CLI 终端；`play` 只发送输入，并在本地世界给同伴画名牌（`src/client/play.lua`、`src/hack/nameplates.lua`）。`SuppressLocalSim`、`ApplySnapshot` 没有真实实现。原因见 [blockers.md](blockers.md)。
- 四个客户端的原生攻击由对应权威角色执行：已完成，同一实机记录，见 [four-player-run.md](four-player-run.md)。

## 阶段 3：跑起来的规则

部分完成。

- 一人倒下时其他人能继续打同一只怪：已完成。倒地同夜 1 HP 复活见 `src/hack/primary_down.lua`、`src/hack/world_night.lua`。
- 全灭返营：已完成，同上两个文件。权威的 `EndRun` 命令在 `src/gameplay/commands.lua`、`src/authority/loop.lua`。
- 一次祝福只发给指定的那个席位：已完成。`src/hack/guest_boon.lua`、`src/hack/stock_boon.lua`、`src/client/boon_menu.lua`，实机结果见 [four-player-run.md](four-player-run.md)，规则见 [room-rewards.md](room-rewards.md)。
- 十字路口共享任务、分席钱包、花园、私有进度档：已完成。[private-crossroads.md](private-crossroads.md)、`src/hack/hub_wallet.lua`、`src/hack/hub_garden.lua`、`src/hack/crossroads_profile.lua`。
- 开门、选路线与守卫战役：独立场景与工具已有，见 [campaign-route.md](campaign-route.md)、[campaign-guardians.md](campaign-guardians.md)；整局连续通关未验收。

## 阶段 4：专用服务器

部分完成。同一套 `serve`，玩家席为 0。后台继续模拟由启动参数 `/RequireFocusToUpdate=false` 满足（`tools/party/host.ps1`、`tools/stages/stage.ps1`），`SetFocusTick` 因此未实现，目前不需要。

- 权威进程没有本地玩家席，客人仍能打同一只怪：已完成。四个独立 CLI 连接一个 `serve` 游戏共同清场，见 [four-player-run.md](four-player-run.md)「实机结果」。
- 权威窗口在后台时，客人的输入仍被结算：已完成，同一实机流程在后台窗口下运行，启动参数见上。
- 断线的名字回到原来的席位：已完成。[architecture.md](architecture.md)「席位」，`tests/net_smoke.py`。
- 没有显卡的专用机器：不支持，`serve` 仍需要窗口和 D3D12 设备。

## 阶段 5：手感

未开始。本机移动预测和远程插值依赖客户端呈现权威世界（阶段 2）。

- 客人自己的移动在输入后立刻动起来，权威纠正位置：未开始。
- 远程单位不在两拍快照之间停住：未开始。

## 阶段之间怎么推进

本地控制、原生角色适配和离线传输可以各自验证。游戏调用写进 `src/hack/` 并使用明确的接口，`gameplay` 和 `authority` 只通过接口访问。

## 下一阶段

待定，见 topic。
