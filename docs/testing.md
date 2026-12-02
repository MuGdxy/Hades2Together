# 测试原则（用户决定 D035/D037/D038/D042/D053，所有任务必读）

游戏状态是一个闭包，每个行为都是对状态的一次改变。测试只做一件事：

**前态 + 一个状态转移动作 + 读回后态是否符合预期。**

1. **前态只用 CLI 直接写入，或从检查点恢复。** 不用任何不稳定过程造前态：不让 bots 打怪来清场，不让怪打玩家来扣血或致死，不等对话播完。
   - 要清场：CLI 清怪。要玩家受伤/倒下：CLI 扣血或 CLI 杀死该席。要奖励出现：CLI 指定奖励并清场。
2. **测试是针对性的。** 与被测对象无关的过程在前态里排除。例：测领奖时前态写入“已见过该神”，不出首次见神对话；只有测对话本身才打开对话。
3. **携带/跨房测试从“已持有”的前态出发。** 例：英雄持有祝福 → CLI 换房 → 读回。
4. **动作只有一个**，通过 CLI 触发原版入口。GUI 只需调用同一函数（D037）。
5. **不用固定等待。** 一律带超时轮询状态变化（`trio wait ...`），超时也打印读回（D053）。
6. **验收以数据读回为准**（权威 + 各访客），截图/视频只是附件（D038）。
7. **每次实机跑都录像发布**，失败也发布（D042）。
8. bots 只用于被测对象就是战斗本身的时候。

## 发行包与测试包（D029）

发行包只有 `src/`（`thunderstore.toml`）。测试前态命令与诊断都在测试包或开关后面，dual/trio 的 `prepare`/`reload`（`tools/dual/plugin.ps1`）自动装上：

- `tools/testpkg/` → 插件内 `test/*.lua`，`config.testPackage = true`：`env kill-all`、`enter F_Test|F_Combat01`、访客 `own-input.txt` CLI 输入（`view input|script`、`trio input`）。没装测试包的进程对这些命令回 `ERR unknown command`。
- `config.diagnostics = true`：访客写 `view-status.txt`（视图、本席、木偶、门禁读回）。发行默认关。
- 测试探针（`tools/dual/*-probe.lua`、`dual_*.lua`、`tools/milestone/*`）照旧插在暂存副本里。

文件清单见 [模块](modules.md#发行包与测试包d029)。
