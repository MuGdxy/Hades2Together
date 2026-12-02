# Hades2Together

四个人在同一局哈迪斯 2 里打同一批怪物。权威是一个正在运行的游戏进程：主机玩家的进程，或者一台不占玩家席的专用进程。

## 现状

一台不坐人的权威进程（`serve`）运行唯一的原版世界；每个玩家是一个访客进程（`play`），用自己的窗口看权威世界（木偶 + 本席预测），只向权威发输入、进房就绪和跨图投票。进房屏障（D036）、跨图投票（D039）、席位上下文（D047）、每席祝福已在三实例（trio）实机验收。见 [访客视图](docs/guest-view.md)、[三实例](docs/trio.md)、[测试原则](docs/testing.md)。

**每席资源（perseat）落地前，发行版只支持关存档联机**（启动参数 `/AllowSaveLoad=false`，D060-3）。开着存档也能接入输入，但有任何席在线时权威拒绝写存档（存档守卫，读回 `saveGuard refused ... reason=seats-online`，见 [席位上下文](docs/seat-context.md#104-存档守卫审计-a-x3d060-3)）。十字路口的旧分席经济已删除，访客暂时没有自己的资源和付费操作；访客选祝福暂时只走权威 CLI（`reward choose`）。

还不能做的：Steam 好友邀请与跨机联机未验收。见 [当前卡点](docs/blockers.md)。

发布：[v0.0.2](https://github.com/MuGdxy/Hades2Together/releases/tag/v0.0.2)（pre-release）。下载页 <https://mugdxy.github.io/Hades2Together/>。玩家快捷方式启动本机主机进入 `F_Combat02`，禁用存档。

## 文档

- [架构](docs/architecture.md)：已经定下的决定，以及数据怎么走。
- [模块](docs/modules.md)：每层谁加载、发行包与测试包、热更新、哪些文件不许碰游戏。
- [路线](docs/roadmap.md)：阶段 0 到 5 的顺序、完成标准和各自状态。
- [当前卡点](docs/blockers.md)：未解决的问题和开发约定。
- [控制页与 CLI](docs/cli.md)：游戏启动后用浏览器或命令行操作权威。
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
