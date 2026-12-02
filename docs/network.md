# 网络

权威（`role="serve"`，不坐人）在 `playerPort`（默认 27780）上监听，绑定 `bindAddress`（默认本机回环，跨机时设为权威的局域网地址）。每个访客（`role="play"`）用 `serverAddress`、`playerPort` 和自己唯一的 `playerName` 连接。修改启动配置要重启进程。

Hell2Modding 1.0.125 预加载 `require("socket")`（LuaSocket）。离线测试用带 LuaSocket 的 `texlua`/`luatex --luaonly`。

## 连接与消息

- 帧：4 字节大端长度 + 一条 `Codec` 消息，正文上限 64 KiB。读取按字节和时间预算排空（`src/net/tcp.lua`）。
- 握手：客户端发 `hello { name, protocol = 1, view = 2 }`。**只接受 `view = 2`**：没有声明的连接以 `invalid hello, protocol or view (view 2 required)` 拒绝（D060-1 删除了非视图 play 与 v1 快照）。权威回 `welcome { playerId, maxPlayers }`，席位由连接决定。同名且在线的连接被拒；断线保留名册和该席单位，同名重连建立新的连接代际。
- 访客 → 权威（`client/connection.lua` 的发送白名单，D040）：`hello`、`in`（输入帧，带 `seq`）、`roomReady`（进房屏障，D036）、`exitVote`（跨图投票，D039）、`talk`（对话，D056/D057）、`up`（最小流帧，D080，见下节）。其他类型在客户端就被拒绝并计数。祝福选择暂时只走权威 CLI（`reward choose`），guestui 落地后另定消息。
- 权威 → 访客：每步一份 snap2（可分片）和这一步的 ev2，格式见 [view-protocol.md](view-protocol.md)。snap2 是状态：实体、房间（出口、屏障、出门投票）、每席 `ack`、`hud` 和 `names`（入房各席的显示名，访客的名牌与出门提示用它）。ev2 只是装饰。
- 发送队列最新状态优先：积压时未发出的旧 snap2 被新的替换，其余消息按序必达（审计 B #3）。是否在线只由下节的在线状态判定。重连后 ack 只报本连接的 seq（审计 B #4）。
- `watch = true` 的 hello 是无席只读连接（`config.allowWatch`，测试用，`tools/trace` 录制）；它发任何请求都会被拒并关闭。

## 上行流与在线状态（D080）

**上行流**（D074/D080）：访客的上行是一条持续的流。每个网络步（`client/guest.lua` 的 `Guest.NET_PERIOD`，20 Hz，`Play:step`）至少发出一帧：这一步已发出任何业务帧（`in`、`roomReady`、`exitVote`、`talk`，以及以后十字路口本地模式的 `hubAck`/`hubNack`/`hubCheck`/`hubDelta`/`hubMerge` 等）就不再补；一帧都没发时（例如本地模式不发输入）发最小流帧 `up { tick }`（`tick` = 本连接收到的最新 snap2 tick，没有为 0；`Client:streamMark`/`Client:keepStream`）。没有另起心跳消息类型：流本身就是在线依据，十字路口本地模式的串流与在线判定是同一条流。读控制失败也不会中断流（先发出松开的样本再抛错）。

**在线状态**（`protocol/presence.lua`，记录在 `slot.presence`，由 `Session` 持有）：每席 `online | suspect | offline`。

| 事件 | 结果 | 原因 |
| --- | --- | --- |
| 入席（`hello` 被接受） | online | `joined` |
| 收到该席任何一帧 | 记最后到达时刻；suspect → online | `heartbeat` |
| 距最后到达 ≥ `presenceSuspectSeconds`（默认 3 s） | online → suspect（对所有消费者仍算在线，只在读回与页面上显示） | `heartbeat-timeout` |
| 距最后到达 ≥ `presenceOfflineSeconds`（默认 10 s） | offline；权威随即以 `heartbeat timeout` 关闭该连接、释放席位 | `heartbeat-timeout` |
| 连接关闭（对端关、读写出错） | 立即 offline | `closed` |
| 控制台 `player remove` | 立即 offline | `offline-msg` |

- 为什么不能只看断开：游戏卡死（原版脚本报错对话框让进程活着而游戏线程停住）、远端断电断网时连接不关、也没有离线消息。同机强杀进程时 Windows 会替它关 socket，那是 `closed`。
- 判定在 `Server:poll` 里每个连接**先读完已到的帧再判超时**，所以权威自己卡顿（例如它自己读图）后不会误判：卡顿期间到达的帧刚被读到。时长只是超时保护（D079）；状态变化由帧到达、连接关闭和这一次轮询驱动。
- 没有流的席（控制台 `player add` 造的、从未连上的）没有心跳可超时。
- 已 offline 的席保留使它离线的原因（心跳超时后的关闭不会改成 `closed`）。重新入席是新的连接代际。
- **统一消费者**：`slot.connected` 已删除（读写都会报错，防止合并后遗留代码静默把所有席当离线）。所有消费者只读 `Session.online(session, 席)`、`Session.slotOnline(slot)`、`Session.onlineSeats(session)` 或 `Game:OnlineSeats()`：代表席（D049，`seat_context_game.lua`）、出门投票（D039）与主线投票（D057）、集合（D066）、对话上报席接管、主线补记（D066 回线）、进房屏障（D036，`Server:roomSyncSeats`）、存档守卫、输入通道、奖励份额、倒地判定、名牌。十字路口本地模式的汇合（D072，hub 合入后）同样只读这一个状态。suspect 的席仍被等待；只有 offline 才不计。
- 读回（权威 `status.txt`，每个名册席一行，另有一行配置）：

  ```
  presence seat=2 state=offline reason=heartbeat-timeout since=1733071244.512 last=1733071234.498 gap=10.014 maxGap=10.014 frames=4210 transitions=3 trail=online:joined,suspect:heartbeat-timeout,offline:heartbeat-timeout longGaps=1733071244.512:0.731
  presenceConfig suspect=3 offline=10 online=1
  ```

  `last` 最后到达时刻，`gap` 距今，`maxGap` 入席以来最大到达间隔，`longGaps` 最近 4 次 ≥ 0.5 s 的间隔（到达时刻:间隔），`trail` 最近 6 次转换。名册行 `roster=1:Name:up` 的 up/down 也来自它（up = 非 offline）。控制页每席卡片显示状态、原因、距上次到达、最大间隔与转换次数。trio：`trio presence [<席>]`、`trio wait presence <席> <状态>[/<原因>]`、`trio crash <席> freeze|resume|kill`（[trio.md](trio.md#在线状态d080)）。

## 权威一步（`Server:step`）

轮询连接 → 按连接席位执行请求（输入经 `Game:SubmitInput`，与 CLI 同一函数；`exitVote` 经 `Game:ExitVote`）→ `Game:ReadActors()` 投影 → 更新进房屏障 → 构建 snap2/ev2 发给每个视图连接。返回值的 `actors` 是这一步的投影（权威窗口名牌与测试探针读它），不上线。

## 测试

`texlua tests/run.lua`（含 TCP 分席、输入、重连、热更新换类）、`tests/hub_party.lua seats|reconnect`（四席 TCP 与重连）、`tests/netfix.lua`（背压、读取上限、重连 ack、跟随超时）、`tests/presence.lua`（在线状态：心跳超时、关闭、最小流帧、权威卡顿、消费者、客户端补帧）、`tests/room_sync.lua`、`tests/exit_vote.lua`、`tests/world_view.lua`（watch 与 view 连接、名字）。全部由 `python tests/all.py` 运行。
