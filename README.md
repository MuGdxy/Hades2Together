# Hades2Together

四个人在同一局哈迪斯 2 里打同一批怪物。权威是一个正在运行的游戏进程：主机玩家的进程，或者一台不占玩家席的专用进程。

## 现状

一个权威 Hades II 进程里的四个原生席位，已能各自接收输入、移动、攻击、领取各自的祝福、换房重新绑定、倒地后同夜 1 HP 复活、全灭返营。见 [四人实机流程](docs/four-player-run.md)。访客目前是 CLI 终端：`input <x> <y> [动作]`、`boon ...` 经 TCP 27780 连接。`play` 客户端只发送输入，并在本地世界里给同伴画名牌、给自己画金色箭头，不呈现权威世界。

还不能做的：访客看不到权威世界（`SetCamera`、`SetAggroTargets`、`SetFocusTick`、`ApplySnapshot`、`SuppressLocalSim` 在 `src/hack/game.lua` 里尚未实现）；权威窗口在后台时模拟会停；Steam 好友邀请和四台电脑联机未验收。见 [当前卡点](docs/blockers.md)。

发布：[v0.0.2](https://github.com/MuGdxy/Hades2Together/releases/tag/v0.0.2)（pre-release）。下载页 <https://mugdxy.github.io/Hades2Together/>。玩家快捷方式启动本机主机进入 `F_Combat02`，禁用存档。

## 文档

- [架构](docs/architecture.md)：已经定下的决定，以及数据怎么走。
- [模块](docs/modules.md)：每层谁加载、hack 接口、哪些文件不许碰游戏。
- [路线](docs/roadmap.md)：阶段 0 到 5 的顺序、完成标准和各自状态。
- [当前卡点](docs/blockers.md)：未解决的问题和开发约定。
- [控制页与 CLI](docs/cli.md)：游戏启动后用浏览器或命令行加入假玩家。
- [独立开发场景](docs/stage-setup.md)：Crossroads、Moros 预言和战斗房的准备命令。
- [四人实机流程](docs/four-player-run.md)：四条玩家连接、同场清敌、逐席领取与录像归档。
- [十字路口私有进度档](docs/private-crossroads.md)：共享任务、分席钱包、花园和私有存档。
- [守卫独立场景](docs/campaign-guardians.md)与[战役路线](docs/campaign-route.md)。
- [网络](docs/network.md)、[输入](docs/input.md)、[房间奖励](docs/room-rewards.md)。

## 测试

在仓库根目录执行：

```powershell
python tests/all.py                  # 全部
python tests/all.py --tier offline   # 只跑离线
python tests/all.py --list           # 列出用例
lua tests/run.lua                    # 离线 Lua 总套件
```

`all.py` 另支持 `--tier local|all`、`--lua <exe>`、`--scripts <Content/Scripts>`、`-k <子串>`。
