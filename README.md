# Hades2Together

多人合作联机 Mod for **Hades II**。权威进程运行唯一的原版游戏世界，访客玩家通过最小同步与原版引擎呈现实时联机，完整跑通从新档开场到真结局片尾与尾声全流程。

## 下载与技术分享

- **下载页**：<https://mugdxy.github.io/Hades2Together/>（安装说明、联机指南与实机演示）
- **技术分享**：<https://mugdxy.github.io/Hades2Together/tech/>（基于计算图的最小同步、交互式计算图浏览器，以及纯可见性子图原版呈现原语的收集与抽象）

## 开发文档

- [架构](docs/architecture.md)：核心设计决定与数据流。
- [模块](docs/modules.md)：各层加载边界、发行包与测试包、热更新约定。
- [路线](docs/roadmap.md)与 [M0 全流程验收报告](docs/research/milestone-m0-report.md)：阶段目标与实机验证记录。
- [当前卡点](docs/blockers.md)：已知限制与开发约定。
- [访客视图](docs/guest-view.md)、[三实例](docs/trio.md)、[控制页与 CLI](docs/cli.md)、[测试原则](docs/testing.md)。
- [网络](docs/network.md)、[输入](docs/input.md)、[房间奖励](docs/room-rewards.md)。

## 运行测试

在仓库根目录执行：

```powershell
python tests/all.py                  # 全部
python tests/all.py --tier offline   # 只跑离线
python tests/all.py --list           # 列出用例
lua tests/run.lua                    # 离线 Lua 总套件
```

`all.py` 另支持 `--tier local|all`、`--lua <exe>`、`--scripts <Content/Scripts>`、`-k <子串>`。

## 开源协议与免费承诺

- **模组本体永久免费开源**：本项目采用 **[GNU General Public License v3.0 (GPLv3)](LICENSE)** 开源协议，并附带针对 *Hades II* 游戏本体、Steamworks 运行库与 Hell2Modding 加载器的 [GPLv3 第 7 条链接豁免](LICENSE-EXCEPTION.md)。
- 任何基于本模组的修改与再分发都必须遵循 GPLv3 同步开源；模组本身及本地/P2P 联机永不收费。
- 本项目为非官方社区模组，不分发任何 *Hades II* 原版游戏文件，所有联机玩家均需拥有正版 *Hades II*。

