# 快照 v2 与事件流：权威端实现说明

固定接口见 [访客呈现研究 §9](research/guest-render.md#9-快照-v2-与轨迹格式lead-定稿后续实现的固定接口)。本文只记录权威端实现（`src/protocol/messages.lua`、`src/hack/world_view.lua`、`src/authority/server.lua`）与 §9 的差异和补充，以及测试工具 `tools/trace/`。

## 握手

- `hello` 增加两个可选字段：`view = 2` 表示客户端要 v2；`watch = true` 表示无席位只读连接。`Messages.hello(name, protocol, view, watch)`。
- 不带 `view` 的客户端照旧只收 v1 `snap`。带 `view = 2` 的连接每步先收 `snap`，再收 `snap2`（可能分片），再收自上一步以来的 `ev2`。
- `watch = true` 只在权威配置 `config.allowWatch = true` 时接受（默认 `false`，`tools/dual/prepare.ps1` 只给权威包打开）。watch 连接不占席位、不进 `Session`、不计入握手配额，最多 4 个；回复 `{ t = "welcome", protocol = 1, watch = true }`（没有 `playerId`）；它发来的任何消息都回 `error "watch connection is read-only"` 后断开。watch 连接收全部席位的 `ui` 事件；玩家连接只收 `s == 自己席位` 的 `ui`。

## snap2 与 §9 的差异

| 字段 | §9 | 实现 |
| --- | --- | --- |
| `ack` | `{ [1] = 880, [2] = 412 }` | 长度为 `maxPlayers` 的数组，空席为 `0`（Codec 没有稀疏数组和数字键对象）。 |
| `hud` | `{ [2] = {...} }` | 长度为 `maxPlayers` 的数组，空席为 `false`；有英雄的席为 `{ hp, mhp, mp, mmp }`。`mp/mmp` 取该席单位表的 `Mana/MaxMana`，没有则为 0。 |
| `room` | 必有 | 权威没有已加载房间（读图中、标题）时省略，`ents` 为空。`combat` = 本房遭遇存在且 `Completed == false`；`exits` = `room.ExitsUnlocked`。 |
| `part`、`parts` | 无 | 超过 `Codec.MAX_BYTES - 1024` 字节或 1024 个实体时按 `ents` 二分拆片，每片带 `part`（1 起）和 `parts`，并重复 `tick/time/room/ack/hud`。访客按同一 `tick` 合并全部分片。未拆分时不带这两个字段。 |
| 实体 `id` | 地图对象另给 | 所有实体都带原生 `id`（英雄、敌人也带，便于调试）。访客只对地图自带对象用 `id` 直接作用到本地对象。 |
| 实体 `sub` | 无 | `obj` 的种类：`door`、`loot`（`LootObjects`，祝福等奖励）、`pickup`（`MapState.ActiveObstacles` 中 `OnUsedFunctionName == "UseConsumableItem"` 的消耗品）、`breakable`（`GenusName == "Breakable"` 或带 `BreakableValueOptions`）。 |
| 实体 `st` | `"locked"` 等 | 门 `locked/unlocked`（`MapState.OfferedExitDoors[id].ReadyToUse`）；`loot`/`pickup` 为 `present`，消失即不再出现在 `ents`；可破坏物 `intact`，被毁后保留同一 `k`、最后位置和 `st = "broken"` 直到换房。 |
| `vx/vy` | 速度 | 由相邻两份 snap2 的位置差和权威 `_worldTime` 差得出（不是引擎速度）。 |
| `vis/sc` | 透明度/缩放 | 只在该对象被 `SetAlpha`/`SetScale` 调用过后出现，值为最后一次调用的 `Fraction`。 |
| `proj` 实体 | `c = "proj"` | 弹体只走 `proj`/`pend` 事件，snap2 里没有 `c = "proj"` 的实体。 |

实体键 `k = "<inst>:<首见序号>"`：同一房间实例内，同一原生 id 只要还在快照中、且原版名字不变，就保持同一个键；id 离开快照后再出现，或被另一个原版名字的对象复用，会分到新键；`room.inst` 变化时序号从 1 重新开始。只在事件里出现、从未进入 `ents` 的 id（特效宿主等）也会分到键，访客找不到对应木偶时忽略即可。

## ev2 与 §9 的差异

- 每条 `ev2` 只含同一 `tick` 的事件，`tick` = 产生事件时下一份要发的 snap2 的 tick。单条超过 32 KB（`WorldView.EVENT_LIMIT`，`MAX_BYTES` 的一半）或 1024 条时按 `list` 二分拆成多条同 tick 的 `ev2`。实测最大的一条出现在换房加载瞬间：1216 条事件、56.9 KB，其中 1198 条是 `fx/alpha`（55.6 KB，新地图对象的 `SetAlpha`），现在会拆成两条约 28 KB。
- `fx` 统一带 `op`：`create`（`CreateAnimation`，`name`、可选 `g` = `Group`）、`stop`（`StopAnimation`，`name`）、`alpha`/`scale`（`SetAlpha`/`SetScale`，`val` = `Fraction`，可选 `dur`）、`color`（`SetColor`，`color = {r,g,b,a}`，可选 `dur`）。有 `e` 时不带 `x/y`；没有目标 id 而有 `LocationX/LocationY` 时用 `x/y`。
- `anim` 来自 `SetAnimation`，`sp` = `SpeedMultiplier`（有才带）。`DestinationIds` 会展开成多条。
- `dmg` 来自包装后的 `Damage(victim, triggerArgs)`：`amt` = 调用前后 `victim.Health` 之差（大于 0 才发），`crit` = `triggerArgs.IsCrit`。
- `proj`：`CreateProjectileFromUnit` 的返回值（敌人 AI 的 `AIFireProjectile` 走这里）和引擎触发器 `OnProjectileCreation`（引擎武器，例如英雄法杖）都会产出，按 `ProjectileId` 去重；`p = "<inst>:p<序号>"`；`o` = 发射者键；`x/y` 是发射者当时的位置（不是弹体位置）；`a` = 参数里的 `Angle`，没有就取发射者朝向；`spd/rng` 来自 `GetProjectileDataValue(Speed/Range)`，读不到就省略。`pend` 来自 `OnProjectileDeath`。
- `ui`：来源是现有分席祝福的认领数据（`room.rewards[].claims[]` 的 `opportunity` 与 `grantOptions`），每个（席位，机会）只发一次。`kind` 目前只有 `boon`，`opts` 最多 8 项。
- 资源名（`n`、`clip`、`name`、`g`、`opts[]`）只接受 `^[%w_]+$` 且长度 1–64；不合法的事件在权威端丢弃并计数（`game.worldView.rejected`），不合法的实体名字省略 `n`。

## 包装与热更新

`world_view.lua` 在第一次产出 snap2 时（即第一个 `view = 2` 连接出现时）包装 `SetAnimation`、`CreateAnimation`、`StopAnimation`、`SetAlpha`、`SetScale`、`SetColor`、`Damage`、`CreateProjectileFromUnit`，并注册一次 `OnProjectileCreation`/`OnProjectileDeath` 处理器。包装器先记录再以原参数调用原函数，返回原函数的全部返回值；记录出错用 `pcall` 吞掉，不影响原版。只有权威会话（`Game:ViewSnapshot` 检查 `Session.isAuthority`）会安装。

状态挂在持久的 `Game` 实例上（`game.worldView`）。热更新后，`Game:Step` 每次更新调用 `WorldView.adopt`：发现安装者是旧模块副本时，先用旧副本的 `restore` 把每个全局恢复成原函数（若别人又包了一层，旧包装器改为直通），再由新副本重新包装。引擎触发器无法注销，处理器每次调用都转给当前模块副本。

## ack 的近似

权威把客户端的 `seq` 交给 `Game:SubmitInput`，后者用自己的序号提交给原生采样器。服务端记录 (自有序号 → 客户端 seq) 对照表；`ack[席]` = 原生回执（首席 `hostInput.applied`，访客 `guestInputs[席].sequence`）已覆盖的最大客户端 seq。没有原生回执时退化为“权威已接受提交的最后一个客户端 seq”。原生回执表示采样批次采用了该序号，不等于该帧移动已经在快照位置上体现，可能早一帧。

## 轨迹文件（录制器）

格式（lead 定稿）：

```
H2T-TRACE 2 <seat> <起始tick> <maxPlayers>\n
然后逐条：uint32 BE 接收时间(ms，相对第一条记录) + uint32 BE 长度 + Codec 字节
```

- 录制器是 watch 连接，不记录 welcome；`<seat>` 是 CLI 指定的回放视角（默认 2），`<maxPlayers>` 取第一份 snap2 的 `#ack`。从第一份 snap2 开始记录。回放器收到 hello 后按头部自己合成 welcome。
- `ui` 等按席事件保留全部席位，访客只处理 `s == 自己席位` 的。

命令（权威需 `allowWatch`，默认端口 27780）：

```powershell
.\tools\h2t.ps1 trace record <秒数> <输出文件> [seat]
.\tools\h2t.ps1 trace info <文件>
texlua tools/trace/fight.lua <控制目录> <秒数> [seat]   # 测试用：该席英雄走向最近敌人并挥杖（真实输入）
                                                    # seat 1 写权威的 commands.txt；seat 2 写访客的 dual-input.txt
```

`trace.ps1` 只按 texlua 的退出码判断成败，并滤掉 MiKTeX 的“未检查更新”提示。录制中途连接被关闭（例如 `dual stop`）时录制器保存已收到的部分并正常结束。

`trace info` 打印头部字段、帧数与时长、tick 范围、各消息数、最大帧与 snap2 中位/最大字节、各类实体（按键去重）计数、每个门的状态序列、奖励首次出现的 tick、各事件计数，以及按单位名字分组的 `anim` 片段、`fx` 名字、`dmg` 次数和 `proj` 名字（事件在读完整个文件后按键归属，出生动画先于单位进入快照也能归到该单位），最后一行 `maxFrame` 给出最大帧的类型、tick 和按种类的条数与字节数。

控制页“快照 v2 轨迹（测试工具）”面板：`录制轨迹` 在后台录到 `%USERPROFILE%\Hades2Together\traces\trace-<时间>.h2tt`（`POST /api/trace/action?op=record&seconds=N&seat=S`），`列出轨迹` 显示最近 10 个及最新一个的 `info`（`GET /api/trace`、`GET /api/trace?name=...`）。
