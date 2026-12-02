# 网络

权威（`role="serve"`，不坐人；dual 测试仍用 `"serve+play"`）在 `playerPort`（默认 27780）上监听，绑定 `bindAddress`（默认本机回环，跨机时设为权威的局域网地址）。每个访客（`role="play"`）用 `serverAddress`、`playerPort` 和自己唯一的 `playerName` 连接。修改启动配置要重启进程。

Hell2Modding 1.0.125 预加载 `require("socket")`（LuaSocket）。离线测试用带 LuaSocket 的 `texlua`/`luatex --luaonly`。

## 连接与消息

- 帧：4 字节大端长度 + 一条 `Codec` 消息，正文上限 64 KiB。读取按字节和时间预算排空（`src/net/tcp.lua`）。
- 握手：客户端发 `hello { name, protocol = 1, view = 2 }`。**只接受 `view = 2`**：没有声明的连接以 `invalid hello, protocol or view (view 2 required)` 拒绝（D060-1 删除了非视图 play 与 v1 快照）。权威回 `welcome { playerId, maxPlayers }`，席位由连接决定。同名且在线的连接被拒；断线保留名册和该席单位，同名重连建立新的连接代际。
- 访客 → 权威（`client/connection.lua` 的发送白名单，D040）：`hello`、`in`（输入帧，带 `seq`）、`roomReady`（进房屏障，D036）、`exitVote`（跨图投票，D039）。其他类型在客户端就被拒绝并计数。祝福选择暂时只走权威 CLI（`reward choose`），guestui 落地后另定消息。
- 权威 → 访客：每步一份 snap2（可分片）和这一步的 ev2，格式见 [view-protocol.md](view-protocol.md)。snap2 是状态：实体、房间（出口、屏障、出门投票）、每席 `ack`、`hud` 和 `names`（入房各席的显示名，访客的名牌与出门提示用它）。ev2 只是装饰。
- 发送队列最新状态优先：积压时未发出的旧 snap2 被新的替换，其余消息按序必达；双向都静默 `peerSilentSeconds`（默认 15 s）才判断线（审计 B #3）。重连后 ack 只报本连接的 seq（审计 B #4）。
- `watch = true` 的 hello 是无席只读连接（`config.allowWatch`，测试用，`tools/trace` 录制）；它发任何请求都会被拒并关闭。

## 权威一步（`Server:step`）

轮询连接 → 按连接席位执行请求（输入经 `Game:SubmitInput`，与 CLI 同一函数；`exitVote` 经 `Game:ExitVote`）→ `Game:ReadActors()` 投影 → 更新进房屏障 → 构建 snap2/ev2 发给每个视图连接。返回值的 `actors` 是这一步的投影（权威窗口名牌与测试探针读它），不上线。

## 测试

`texlua tests/run.lua`（含 TCP 分席、输入、重连、热更新换类）、`tests/hub_party.lua seats|reconnect`（四席 TCP 与重连）、`tests/netfix.lua`（背压、读取上限、重连 ack、跟随超时）、`tests/room_sync.lua`、`tests/exit_vote.lua`、`tests/world_view.lua`（watch 与 view 连接、名字）。全部由 `python tests/all.py` 运行。
