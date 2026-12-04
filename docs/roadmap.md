# 开发路径

开发优先使用 CLI、Lua 热更新和游戏外的控制页。通过游戏内开发 GUI 的源码查找游戏 API，需要操作时在 CLI 提供入口。未解决的问题见 [当前卡点](blockers.md)。

测试在仓库根目录执行 `python tests/all.py`，离线 Lua 总套件是 `lua tests/run.lua`。这一套测试必须在每个阶段结束后仍然通过。

每个新增阶段随功能交付 CLI 前态命令（[testing.md](testing.md)：前态只用 CLI 写入或检查点恢复）。

状态标记：已完成、部分完成、未开始。证据指向仓库内的文件或文档。

## 阶段 0：边界

已完成。

协议、席位、TCP 与各机制的原版适配可以不启动游戏就跑通（旧的假世界、权威循环与缩放规则已在 D060-1 删除）。

- 离线可跑通：`python tests/all.py`（`tests/run.lua` 等）。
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

- 权威进程中的 4 个英雄单位各接收对应客户端的操作：已完成。`BindHero`、`PushInput` 在 `src/hack/game.lua`，席 2–4 的原生输入见 `src/hack/guest_input.lua`，首席采样器见 `native/host-input/README.md`，实机结果见 trio 实机（[trio.md](trio.md)）。
- 对同一个敌人 id 的伤害落在同一条血上：已完成。原生遭遇的敌人只有一条血，四席弹体命中记录见 trio 实机（[trio.md](trio.md)；旧的四人流程文档随 stage 系统删除），`ReadActors` 见 `tests/read_actors.lua`。
- 敌人的目标列表里可以出现这 4 个单位：部分完成。倒地席位的目标过滤在 `src/hack/primary_down.lua`（`Down.target`）。D047 第 1 条的敌人选目标由 P5 实现（旧 hack 接口已删除）。
- 镜头能框住存活的英雄：未开始（D047 第 4 条，P5）。
- 新增的游戏调用只在 `src/hack/game.lua`：部分满足。席位相关钩子拆在 `src/hack/*.lua` 各模块，由 `game.lua` 装配，见 [modules.md](modules.md)。
- 离线测试通过：`tests/run.lua`。

## 阶段 2：独立客户端与权威进程

部分完成。

- 传输：已完成。一个 `serve` 加独立 `play` 进程经 TCP 运行，只接受视图连接，见 [network.md](network.md)、`tests/hub_party.lua`、`tests/netfix.lua`。
- 客户端呈现权威世界：已完成。访客视图（木偶 + 本席预测），见 [guest-view.md](guest-view.md)。
- 四个客户端的原生攻击由对应权威角色执行：已完成，同一实机记录，见 trio 实机（[trio.md](trio.md)）。

## 阶段 3：跑起来的规则

部分完成。

- 一人倒下时其他人能继续打同一只怪：已完成。倒地同夜 1 HP 复活见 `src/hack/primary_down.lua`、`src/hack/world_night.lua`。
- 全灭返营：已完成，同上两个文件。结束由原版处理，权威循环只观察。
- 一次祝福只发给指定的那个席位：已完成。`src/hack/guest_boon.lua`、`src/hack/stock_boon.lua`，访客经权威 CLI 选择（ImGui “My rewards” 已删除），实机结果见 trio 实机（[trio.md](trio.md)），规则见 [room-rewards.md](room-rewards.md)。
- 十字路口共享任务、分席钱包、花园、私有进度档：已删除（D060-1），由 perseat 按 D058 重做。
- 开门、选路线与守卫战役：旧的 stage/campaign 系统已删除（D050），由 M0 跳转清单与 milestone 前态原语（[milestone.md](milestone.md)）取代；整局连续通关未验收。

## 阶段 4：专用服务器

部分完成。同一套 `serve`，玩家席为 0。后台继续模拟由启动参数 `/RequireFocusToUpdate=false` 满足（`tools/dual/dual.ps1`、`tools/trio/trio.ps1`），`SetFocusTick` 因此未实现，目前不需要。

- 权威进程没有本地玩家席，客人仍能打同一只怪：已完成。四个独立 CLI 连接一个 `serve` 游戏共同清场，见 trio 实机（[trio.md](trio.md)；旧的四人流程文档随 stage 系统删除）。
- 权威窗口在后台时，客人的输入仍被结算：已完成，同一实机流程在后台窗口下运行，启动参数见上。
- 断线的名字回到原来的席位：已完成。[architecture.md](architecture.md)「席位」，`tests/hub_party.lua reconnect`。
- 没有显卡的专用机器：不支持，`serve` 仍需要窗口和 D3D12 设备。

## 阶段 5：手感

未开始。本机移动预测和远程插值依赖客户端呈现权威世界（阶段 2）。

- 客人自己的移动在输入后立刻动起来，权威纠正位置：未开始。
- 远程单位不在两拍快照之间停住：未开始。

## 阶段之间怎么推进

本地控制、原生角色适配和离线传输可以各自验证。游戏调用写进 `src/hack/` 并使用明确的接口，`gameplay` 和 `authority` 只通过接口访问。

## 下一阶段（V6 → V7）

- **V6 · 多周目「活人冥界（Living Crossroads）」与统一加锁记忆库**：
  - 一周目 100% 保留原版主线与演出；二周目及以后（`StoryResetCount >= 1`）支持由 Agent 扮演三岔路口与奥林匹斯 NPC（复用原生 `DisplayTextLine` 与 `RawText`/立绘/表情，绝不克隆原配音演员声音），依托统一文件锁记忆库与按 `(actor_kind, actor_id)` 硬鉴权的记忆读写工具展开多人多轮动态交互。
  - 无头权威端 H3/H4/H5 零显存专项优化补丁（解决 `SetLang` 主线程等待、`pDxCmdAlloc->Reset()` 与 `.pkg` 资产流推进问题）。
- **V7 · 内容拓展（交易系统、更多武器种类与丰富联机玩法）**：
  - **多人交易系统**：支持联机队友间安全交易祝福、金币/材料与局内道具，拓展跨席构筑协作与资源互补。
  - **更多武器种类与形态扩展**：在兼容原版暗夜武器的基础上，拓展更多联机特色武器种类、形态与多人协同机制。
  - **更多丰富游戏内容**：拓展联机专属试炼、联动事件、同骨骼自定义外观扩展等可玩内容生态。
