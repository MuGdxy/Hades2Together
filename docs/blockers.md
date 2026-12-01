# 当前卡点

以下证据来自 Steam Ship v1.143476 和 Hell2Modding 1.0.125（`a80069739d1333591c7ddfb89b606d9101bd31f4`），以及对应的零售 PDB。`Hades2.exe` 的 SHA-256 为 `a6be16e91683e6fe3e566c5d68c1dcf8992bab9126b856606d57b7115e9c30dc`，`Hades2.pdb` 的 SHA-256 为 `dfebc6219deaaaa1d96dc03fe2866d14ca621e1836f685ff40e989c81d577ea7`。

## 访客呈现

访客是 CLI 终端，不呈现权威世界。`play` 只发送输入，并在本地世界给同伴画名牌（`src/client/play.lua`、`src/hack/nameplates.lua`）。`SuppressLocalSim`、`ApplySnapshot` 在 `src/hack/game.lua` 没有实现，只有 `src/hack/fake.lua` 有。

主要阻塞是无宿主的原版模型无法创建（决定 D010）。原生工厂 `AnimationManager::Create`（RVA `0x25ba80`）允许部分动画没有宿主，`ModelAnimation::Init`（RVA `0x2715c0`）在宿主为空时跳过挂接，但仍调用 `CreateResources`。它在加载模型资源前直接解引用宿主的模型字段（RVA `0x2719df`），素材配置无法绕过。已检查的原版 Ghost 会生成世界对象，Lua FX 句柄经过浮点转换而有精度损失，GUI 动画和缩略图入口分别使用屏幕坐标或消费已有绘制记录，Granny 子模型依赖已有父模型。未构建或试运行呈现探针。

动画片段和时间可以只读观察（`F_Combat01` 探针中英雄 `Melinoe_Staff_Idle`、Brawler `Enemy_Brawler_Move` 的时间推进已验证），但稳定的播放实例代号、语义动作和客户端实际播放均未验证。

## 共享镜头

`SetCamera` 没有在 `src/hack/game.lua` 实现。镜头框住所有存活英雄的行为未验证。

## 敌人多目标

`SetAggroTargets` 没有在 `src/hack/game.lua` 实现。倒地席位的目标过滤在 `src/hack/primary_down.lua`，四个席位同时作为敌人目标尚未单独验证。

## Steam 邀请与跨机联机

Steam 好友邀请未验证。四条 TCP 连接只在本机回环实测；`tools/party/prepare.ps1 -Address` 与私有进度档的 `H2T_PROFILE_BIND_ADDRESS` 可指定局域网地址，跨机未实测。身份认证未做，名字只用于重连和归属。`serve` 仍需要窗口和 D3D12 设备，没有显卡的机器不能当权威。

## 已解决

- 标题画面无法派发命令：玩家快捷方式和 `tools/party/host.ps1` 用 `/DirectLoad=F_Combat02 /DirectLoadShell=false` 直接进图，见 [cli.md](cli.md)。
- 原生移动输入：席 2–4 见 `src/hack/guest_input.lua`，首席走虚拟手柄采样器，见 `native/host-input/README.md`。
- 多席位原生角色生命周期：`native/host-input/private-player.hpp`、`secondary-owner.hpp`，流程见 [four-player-run.md](four-player-run.md)。
- 后台模拟：启动参数 `/RequireFocusToUpdate=false`（`tools/stages/stage.ps1`、`tools/party/host.ps1`、`tools/party/guest.ps1`、`tools/profile-control.ps1`）。`SetFocusTick` 因此未实现，目前不需要。标题画面不触发 Lua 更新只针对标题画面，直接进图正常。
- 换房重新绑定：`src/hack/guest_transition.lua`。
- 倒地同夜复活与全灭返营：`src/hack/primary_down.lua`、`src/hack/world_night.lua`。
- 各席领取各自祝福：`src/hack/guest_boon.lua`。
- 十字路口共享任务、分席钱包、花园、私有进度档：[private-crossroads.md](private-crossroads.md)。
- 默认房 `F_Test` 缺少 `map_text`、会回退到会写存档的 `F_Opening01`：改用已有地图的房间并加 `/AllowSaveLoad=false`，见 [cli.md](cli.md)。

## 开发约定

- 优先通过 CLI 操作游戏，优先通过 Lua 热更新迭代，优先在游戏外的控制页查看和操作开发状态。游戏内开发 GUI 的代码可以用来查游戏 API，需要操作时在 CLI 暴露对应能力。
- 保持网页服务在独立进程的 `127.0.0.1:27779`。隔离测试使用 `/AllowSaveLoad=false` 并跳过存档菜单。`Campaign` 进入原版正式开局房 `F_Opening01`，独立场景使用各自的起始房间。
- Lua 兼容 5.2。插件内不要用 `os.execute`。测试在仓库根目录执行 `python tests/all.py`，离线 Lua 总套件是 `lua tests/run.lua`。
- 提交作者必须是 `MuGdxy <lxy819469559@gmail.com>`。不要改 git config，用每次提交的环境变量。推送按需使用代理：`git -c http.proxy=<代理地址> push`。不要 force-push `main`，除非用户明确要求。
