# 模块

一个进程按 `config.role` 加载其中几层：`serve` 是不坐人的权威（D048/D049），`play` 是访客（始终是访客视图，R1）。没有“权威兼席位”的角色（D060-5，P3 删除 `serve+play`）。

## 发行包与测试包（D029）

`thunderstore.toml` 只把 `src/` 打进发行包。测试专用的代码不在 `src/`：

| 包 | 内容 | 谁装 |
| --- | --- | --- |
| 发行包 `src/` | 下表各模块 | 玩家（Thunderstore） |
| 测试工具集 `kit/*.lua` → 插件内 `kit/*.lua` | `kit/enemy.lua`：`enemy list\|lock\|unlock\|spawn`（锁怪定位、禁 AI/反击与测试刷怪）；`kit/teleport.lua`：`teleport <seat> <x>,<y>\|near <obj> [dist]`（测试席位传送）；`kit/own_input.lua`：分席 `own-input-<seat>.txt` / 共享 `own-input.txt` CLI 脚本输入；`kit/authority.lua`：`env kill-all\|keep-one\|cage\|wheel`、`enter F_Test\|F_Combat01`、`weapon`、`trait`、`wallet set` 等前态控制；`kit/npc.lua`：对话前态 `npc queue\|spawn\|bring\|list`；`kit/bossmp.lua`：`aggro force`、`effect`、`bossmp`；`kit/seatnav.lua`：`seatnav` 动作与不变量门禁；`kit/serialtrace.lua`：运行时执行轨迹（D076）；`kit/init.lua` 统一挂载到候选模块上 | 测试暂存环境，同时写 `config.testPackage = true`、`config.diagnostics = true` |
| 测试探针 | `tools/dual/authority-probe.lua`、`guest-probe.lua`、`tools/trace/view-probe.lua` 插在暂存副本的 `server.lua`/`play.lua` 末尾；`dual_god.lua`、`dual_hits.lua`、`dual_reset.lua`、`dual_seatctx.lua`、`dual_aim.lua`、`tools/milestone/*` | 同上 |
| 离线测试辅助 | `tests/lib/loopback.lua`、`tests/lib/transport.lua` | 只在 `tests/` 里 |

命令与控制页对测试使用者不变（D037）：控制台用 `Console.extend` 接入包里的命令，控制队列把 Game 交给它们，`Menu.publish` 写 `Game:TestStatusLines()`，`Play.scriptSample` 给出 CLI 脚本样本。`tests/run.lua` 检查 `src/` 里没有这些入口。

## 常驻状态格式（热更新边界）

热更新只换类，活对象（席位记录、服务器连接、流、视图、本席、门禁、Game 实例）留在进程里。新旧代码必须能互读这些对象，否则热更新后每帧报错（presence 第 2、3 轮实机：别的分支热更新到 `slot.presence` 席位上，读 `slot.connected` 每帧抛错）。

- 持有常驻对象的模块声明 `STATE_SCHEMA = <整数>`（现有：`protocol/session.lua` = 2，`authority/server.lua`、`authority/web.lua`、`multiplayer/cutscene.lua`、`multiplayer/party_voice.lua`、`net/tcp.lua`、`client/play.lua`、`client/connection.lua`、`client/view.lua`、`client/own_seat.lua`、`client/guest.lua`、`hack/guest_gate.lua` = 1；`multiplayer/dialogue.lua` = 2：对话状态 game.talk，D075 第二段换了格式；`hack/game.lua` = 2：P5 的房间奖励份额记录）。**改了常驻对象的格式、新旧代码不能互读时，把该模块的版本加一**；只是新增字段、由 `migrate` 补齐的不用改。
- 协调器 `src/reload.lua` 把候选模块图里所有声明汇总成摘要（`路径=版本` 排序拼接，状态行用 8 位短 id），与正在运行的摘要不同就**拒绝这次热更新**：保留正在运行的一份，日志 `Lua reload refused: resident state schema changed (...)`，`H2TReload.refused` 加一（探针写 `schema=`、`refused=`）。只有重启能装入这些文件。
- `trio reload`/`trio run` 看到任一实例的 `refused` 增加就立刻停止并重启三实例（`state = restarted`，`note` 说明原因）；`dual reload` 回 `restart-required`。机制出现之前的构建摘要为空，协调器文件不同时照旧由 `Test-DualCoordinatorChanged` 重启。
- 离线测试：`tests/reload.lua`（拒绝、计数、保留运行的一份、改回后照常热更新、摘要格式），`tests/trio_presence.ps1`（拒绝 → 重启，接受 → 不重启）。

## 发行包模块

| 路径 | 进程 | 职责 |
| --- | --- | --- |
| `src/main.lua` | 全部 | Hell2Modding 入口：读配置，交给 `reload.lua`；热更新时重读可热改的配置键（`exitVoteSeconds`、`runClearSeconds`、`roomSyncTimeout`、`roomSyncIdleSeconds`、`cutsceneTimeout`、`followTimeout`、`presenceSuspectSeconds`、`presenceOfflineSeconds`、`connectSeconds`、`welcomeSeconds`、`diagnostics`、`scale`、`webEnabled`、`webBind`、`webPort`、`authorityPresentation`）。 |
| `src/reload.lua` | 全部 | 协调器：构建候选模块图并校验、门禁卸装、活对象换类（`rebind`）、每帧调度（控制队列、服务器网络步、`authWeb` HTTP 步、权威窗口名牌、访客帧管线）。它本身不能热更新。；常驻状态格式检查（见下）。 |
| `src/config.lua` | 全部 | 角色、端口、时长、`seatContext`、`diagnostics`（默认关）、`scale`（D058-7 人数系数）、`webEnabled`/`webBind`/`webPort`（D055 内置 HTTP）。 |
| `src/migrate.lua` | 全部 | 热更新的状态迁移：按新模块的 `new()` 补齐活状态缺的字段。 |
| `src/protocol/` | 两边 | `messages.lua`（hello 必须 `view = 2`；snap2/ev2、roomReady、exitVote、talk）、`codec.lua`、`actions.lua`、`session.lua`（名册；每席的在线状态记录），`presence.lua`（在线状态机，D080：上行流最后到达 → online/suspect/offline）。 |
| `src/net/tcp.lua` | 两边 | 长度前缀的非阻塞 TCP，最新状态优先的发送队列。 |
| `src/authority/server.lua` | 权威 | 接入、分席（D087：新身份只在十字路口入座，一夜中挂起排队，`Session.admit`/`Game:JoinFacts`，读回 `join` 行）、验证输入，每步把 `Game:ReadActors()` 投影成 snap2/ev2 发给每个视图连接（无 v1 快照）。 |
| `src/authority/web.lua`、`web_ui.lua` | 权威 | D055 进程内置非阻塞 LuaSocket HTTP 状态与运维服务（`GET /`、内存直读 `GET /api/status`、与 CLI 共用 `Menu.execute` 的 `POST /api/cmd`；[auth-web.md](auth-web.md)）。 |
| `src/multiplayer/mp_api.lua` | 两端 | D136 接口二（显式中心化 Multiplayer API 门面与统一 `Fallback` 兜底计数）：集中收拢所有**原版单机引擎机制之外**因多人联机额外新增的机制，与 `src/hack/`（原版引擎钩子与席位适配）及 `src/gameplay/`（原版脚本静态元数据与纯数据表）严格分层。 |
| `src/multiplayer/nav_scatter.lua` | 权威 | D123 多人编队散射与无碰撞导航纯算法核心（有界连通域 Flood-Fill、Chamfer SDF、带约束二次优化散射、8 邻域防切角 A\* / Supercover LOS，零引擎依赖）。 |
| `src/multiplayer/barrier.lua`、`consensus.lua`、`room_sync.lua`、`exit_vote.lua`、`dialogue.lua`、`run_clear.lua`、`cutscene.lua`、`party_voice.lua` | 权威 / 两端 | 多人协同同步原语与纯状态机：通用全员屏障（`barrier.lua`）与共识投票（`consensus.lua`）、进房屏障（D036）、跨图投票（D039）、共享对话状态与选项投票（D056/D057/D075）、每席结算画面关闭（D061-2）、锁操作过场/播片全局同步屏障与逐席 `watching`/`skipped`/`done` 状态机（D093）、文本带宽小队语音/战术呼叫路由（D114/D128）。 |
| `src/multiplayer/aggro.lua`、`enemy_scale.lua`、`camera.lua`、`shares.lua`、`boon.lua` | 权威 / 两端 | 多人战斗与奖励分摊纯规则：多席敌人仇恨目标选择（D047 P5）、按在线人数缩放敌人血量/伤害系数（D058-7/D086）、全员同屏包围镜头计算（D047 P5）、每席房间奖励份额账本（D001/D025）与多席并发祝福选择/认领状态机。 |
| `src/multiplayer/seat_config.lua` | 两端 | 本席配置：读取、版本、访客本地建哪些特质（审计 B #1）。 |
| `src/multiplayer/seat_state.lua`、`world_merge.lua`、`closure.lua` | 两端 | 个人/世界/派生分区表（GameState 全部顶层键、CurrentRun 记录、分拆表的表+键规则、合并算子、可达性，extract/compose/diff/apply/chunk/commit/digest，`docs/perseat.md`）；可交换世界键（D070 第 2 类：sum/max/union/once）的增量归约；玩家个人闭包跨世界携带与剥离（D088）。 |
| `src/multiplayer/seat_wallet.lua` | 两端 | 每席钱包作为该席窗口的状态：版本、`own.wal` 发送规则（perseat）。 |
| `src/authority/hub_stream.lua` | 权威 | D074/D076 持续状态串流与提交标记引擎：令牌桶控速、带期限/优先级调度与急需提交抢占后台预热、跨席共享世界单元编码去重缓存（`newSharedCache`）、聚合带宽紧迫度配额（`allocateBudgets`）；纯 Lua 无游戏/socket 依赖（[netflow.md](research/netflow.md)）。 |
| `src/gameplay/mainline_choices.lua`、`presentation_effects.lua`、`talk_effects.lua`、`talk_lines.lua`、`value_graph.lua` | 权威 / 两端 | 原版单机脚本静态元数据与纯数据序列化：主线对白选择与送礼档位清单（`choice_gates.py` 生成，D063/D064）、无头演出下沉原语表（`authlean_audit.py` 校验，D078/D079）、原版叙事行函数读写分类表（`talk_effects.py` 生成，D075）、`TextLines` 遍历器与通用图序列化（`h2t-graph 2`，D083）。 |
| `src/hack/game.lua` | 游戏进程 | Game 类的组装：`Game.PARTS` 各部分的方法并入 Game；构造、`Install`、`Step`、`OnMap`。 |
| `src/hack/seat_personal.lua` | 权威 | 每席个人状态随席位上下文交换（按玩家身份存、世界条目转发世界库存）、唯一写入口 `applyOps`、`writeEach`、钱包读回（perseat）。 |
| `src/client/wallet_hud.lua` | 访客 | 本席钱包的 HUD 一行（只显示，D073）。 |
| `src/hack/task_alias.lua` | 权威 | H2T 包装层声明它所运行的原版函数（`TaskAlias.wrap(wrapper, inner)`，弱键）：ThreadInSeatContext 的个人保持、对话任务标记、全员入口标记、对白行函数；运行时轨迹按原版函数给行为命名（D076，`docs/research/serialcheck.md`）。 |
| `src/hack/world_purchase.lua` | 权威 | 世界购买：在线各席确认、各付原价、世界效果一次、产物每付款席/世界一份；持有类条件与“买得起”的团队视图（perseat 第二段，D058-2/D061-6/D061-7）。 |
| `src/hack/team_gift.lua` | 权威 | 送礼按席；主线档送礼为团队事件，离线席上线补写送礼记录（perseat 第二段，D064/D066）。 |
| `src/hack/quest_log.lua` | 权威 | 命运之书：查看与领奖是世界写入，在该席上下文按原版判定；奖励每个在线席一份、离线席写分区；完成按团队判定（M0 G11，D060-2/D068-3，[story](story.md)）。 |
| `src/hack/flashback.lua` | 权威 | 回忆房：发起者在其上下文里跑原版 `SetupFlashback03` 扮演克洛诺斯，其余席隐藏冻结，原版结束后显形到身旁（M0 G12，D061-8）。 |
| `src/hack/credits.lua` | 权威 | 片尾：阶段进快照（`room.cr`），每席英雄隐藏，滚动时长按时间表读回（M0 G13，D078）；`story status` 读回。 |
| `src/gameplay/credits_time.lua` | 共用 | 片尾时间表：按原版 `SpawnCredit` 的等待从 `CreditsData` 算出每条的开始时刻与总长。 |
| `src/client/story_view.lua` | 访客 | 回忆的换装/隐藏/镜头与片尾的场景、原版 `SpawnCredit` 滚动，按 `room.fb`/`room.cr` 呈现。 |
| `src/hack/room_track.lua` | 游戏进程 | 每次地图加载跟踪的原版房间（战斗房与 Hub）。 |
| `src/hack/actors.lua` | 权威 | 英雄、敌人、房间（出口、遭遇、奖励与每席认领）的投影，snap2 来源。 |
| `src/hack/seat_bind.lua` | 权威 | 绑定层（P3）：原版单位属于哪一席（`StockSeat`）、`SeatHero(seat)`、`SeatWorld`；访客席原生单位、出生点、法杖、该 run 的席位英雄表。 |
| `src/hack/input_route.lua` | 两边 | 本机设备采样、每席一条输入路由（`InputChannel`：原版单位那一席进 `host_input.lua`，其他席进 `guest_input.lua`）、回执、`Use`→`SeatUse`、`PadOwner`、D044 控制模式。 |
| `src/hack/reward.lua` | 权威 | 奖励 CLI 后端（D037）、每席祝福选择与认领（同一路径）、`SeatUse`、原版奖励观察与 `UseLoot` 钩子。 |
| `src/hack/exit_door.lua`、`run_clear.lua`、`cutscene.lua` | 权威 | 跨图投票接线与权威窗口提示；原版 `OpenRunClearScreen` 接管（D061-2/D078/D079：权威跑原版记录与等待信号，状态进 `room.clear`，每席独立关闭）；D093 锁操作过场/播片全局同步屏障（自动挂接 `BossIntro` 与守卫阶段转场、冻结敌人/弹体、全员无敌与 `SeatInputBlock("cutsceneBarrier")` 锁输入、`snap2.room.cut` 广播与 `cutscene` CLI）。 |
| `src/hack/hub_mode.lua` | 权威 | 十字路口本地模式（D068，`docs/research/hub-local.md`）：Hub 里给每席发一次要装入的状态（死亡回营时取原版 `StartDeathLoop` 之前的状态），snap2 标 `room.mode = "local"`。 |
| `src/client/hub_local.lua` | 访客 | 十字路口本地模式：收持续串流（D074），提交标记到达后在内存里装入并按原版 Hub 加载路径载自己的图；固定帧检验（D069-3）前先把本席个人增量经上行发出、等回执；位置中转与他席木偶（H3）；房间不再是本地模式时回木偶模式。 |
| `src/multiplayer/world_merge.lua` | 两端 | 可交换世界键（D070 第 2 类：sum/max/union/once，按 perseat 分区表的合并算子；GameState 与本夜 CurrentRun 两个根，CurrentRoom 下的嵌套键不算）的快照、增量算子操作（add/max/union/once）与按算子归约；排他世界键不走这里（申请，D069-2）。纯数据。 |
| `src/hack/hub_claim.lua` | 权威 | 十字路口的世界申请（H5，hub-local §1.3 (a)）：按到达顺序逐个服务，原版判定后在申请席上下文里跑原版函数，申请席收世界 + 个人重装、他席收世界重装，回 `hubClaimResult`；被拒回原因。种类表 `KINDS`：`harvest`、`plant`、誓约台租约 `shrine`/`shrineClose`（§1.3 (b)）、走时 `time`。状态行 `hubClaim served= denied= failed= queued= last= shrine= leaseLast=`。 |
| `src/hack/world_clock.lua` | 权威 | 世界时钟：原版按“刻”走时（夜里进新房的 `GamePhaseTick`、Hub 事件的 `TimePassesPresentation` 等），三个函数 `GardenTimeTick`（世界）、`CookTimeTick`（世界）、`MailboxTimeTick`（个人）。走时只在权威上发生一次：访客本地调用经门禁转成 `time` 申请；花园与釜走一次，邮箱按在线席各在自己上下文里走一次（钩原版 `MailboxTimeTick`）。状态行 `worldClock calls= GardenTimeTick= CookTimeTick= MailboxTimeTick= mailboxSeats= last=`。 |
| `src/hack/seat_uplink.lua` | 权威 | 每席个人增量的唯一接收端（H4、D075 共用）：按席版本收 `seatDelta` 分片与 `seatCommit`，组装、摘要校验、逐路径只收个人分区（世界路径拒收计数），经 perseat 的 `Game:SeatPersonalApply` 写入，回 `seatAck`（重发时给出权威版本）；每席发件箱 `SeatSend`/`TakeSeatMessages`。状态行 `seatUplink seat=`。 |
| `src/client/seat_uplink.lua` | 访客 | 本席个人增量的唯一发送端：私聊记录（`client/talk_local.lua`）与十字路口本地游玩（`client/hub_local.lua`）共用一个版本计数；一次只有一个版本在途，重发回执时在权威版本上重建同一组增量（同一基版本只重建一次）。视图状态行 `seatUplink v=`。 |
| `src/hack/dialogue.lua` | 权威 | 对话（D056/D057）：原版 `PlayTextLines`/`DisplayTextLine`/`AutoAdvanceNarration` 的钩子（注册表 owner `talk`）、发起者推进与投票交付、席位对 NPC 的 Use（`UseNpc`，由 `SeatUse` 调用）、snap2 `room.dlg`、对话中输入阻断。 |
| `src/hack/room_sync_hook.lua` | 权威 | 在原版 StartRoom 里按屏障等待。 |
| `src/hack/seat_context_game.lua` | 权威 | 原版包装注册表的登记（`InstallHooks`）、席位访问器（`StockHero`、`Representative`、`SeatOfHero`）、存档守卫、席位上下文（D047，`seat_context.lua`）的 Game 方法（旧补丁 `seat_scope.lua`、`guest_splash.lua` 已在 P6 删除）。 |
| `src/multiplayer/enemy_scale.lua`、`src/hack/enemy_scale.lua` | 权威 | 按在线人数缩放敌人血量/伤害（D058-7，`docs/scale.md`）：`config.scale` 系数表；原版 `SetupUnit` 血量段之前（`ApplyEnemyTraits` 之后，注册表 owner `scale`）乘血量数据；系数在每场战斗开始（原版 `StartEncounter`）时按在线人数锁定，本场敌人与召唤共用，战斗中不调整（D086）；`scale` 状态行与 `scale status`。 |
| `src/multiplayer/closure.lua`、`src/hack/closure_link.lua`、`src/client/closure_file.lua` | 两端 | 玩家带自己的个人闭包进出（D088，`docs/scale.md` §8）：闭包 = 个人分区（原版字段名）；离开时只交给该席窗口、窗口写自己的 H2T 闭包文件（唯一的访客持久化，拒绝 Saved Games）；加入时剔除世界/主线后经唯一写入口覆盖；`clone` 指定克隆来源。 |
| `src/hack/seat_down.lua` | 权威 | 倒地与一夜结束（D026、D061-3、D080，规则在 `down.lua`，`docs/seat-context.md` §14）的注册表钩子与 `HeroStands`、`SeatIsDown`、`DownSeats`、`DownLine`。 |
| `src/hack/shot_guard.lua` | 全部 | D040 截图守卫：插件首次加载时经加载器 `rom.memory` 字节补丁让 `App::RequestScreenshot` 直接返回（核对钉死的 Steam v1.143476 字节），引擎不再把报错截图写进真实 Saved Games；补丁对象由 `reload.lua` 持有（`docs/trio.md`“真实 Saved Games 守卫”）。 |
| `src/hack/seat_world.lua` | 权威 | 世界事件作用于全员（D081，`docs/seat-context.md` §15）：全员入口内对上下文英雄的原语按席扇出（M5）、世界任务的距离通知改为任一席/全员（M3）、世界时间倍率给其他席单位并进 snap2 `room.tm`（M4）；注册表 owner `seatWorld`。 |
| `src/hack/hooks.lua` | 两边 | 原版函数包装注册表（审计 A X5）：每个原版全局一层、按优先级有序、可卸载、热更整体重建（`docs/seat-context.md` §10.2）。 |
| `src/hack/game_util.lua` | 游戏进程 | 各部分共用的小工具。 |
| `src/client/local_seat.lua` | 访客 | 本地英雄：本席手柄采样器、位置与朝向、本席 HUD。 |
| `src/dev/status.lua` | 游戏进程 | status.txt 的夜晚与 bodies 行。 |
| `src/dev/console.lua`、`bridge.lua`、`src/hack/menu.lua` | 权威 | 控制队列：`commands.txt` → 控制台 → Game；写 `status.txt`。 |
| `src/client/play.lua`、`connection.lua` | 访客 | 连接、发送白名单（D040）、输入、roomReady、exitVote、talk。 |
| `src/client/guest.lua` | 访客 | 访客帧管线（可热更新）：网络步、跟随看门狗、视图、本席、诊断文件。 |
| `src/client/view.lua`、`present.lua`、`own_seat.lua`、`exit_prompt.lua`、`dialogue_view.lua`、`boss_bar.lua`、`boon_menu.lua`、`run_clear_view.lua`、`cutscene_view.lua`、`down_notice.lua`、`guest_ui.lua`、`input.lua` | 访客 | snap2 插值与推导、本席预测、出门投票原版提示与按钮、共享对话原版继续/投票按钮、Boss 血条、祝福选择菜单与本地领奖演出、每席结算画面、锁操作过场屏障原版跳过按钮与逐席等待队友提示（D093）、倒地提示、ImGui 调试面板（仅 H2M GUI 打开时绘制）与 `guestUi` 汇总行、输入帧。 |
| `src/hack/guest_gate.lua` | 访客 | 默认拒绝门禁（D040）；状态行在 `guest_gate_status.lua`（`config.diagnostics`）。 |
| `src/hack/puppet.lua`、`nameplates.lua` | 访客 / 权威窗口 | 木偶；席位名牌与本席箭头。 |
| `src/client/appearance.lua` | 两端 | D120 席位外观：9 套原版贴图目录、每席默认/CLI/配置/原版礼服 Trait 优先级、snap2 `app` 字段（权威 `Server:seatAppearance`）、访客给本席英雄与英雄木偶幂等施加贴图/描边/脚底环（`docs/guest-view.md` “席位外观”）。读本地英雄的原版礼服 Trait（`CurrentRun.Hero.Traits`），已登记为原版适配。 |
| `src/hack/world_view.lua` | 权威 | snap2/ev2 的原版事件与状态采集。 |
| `src/hack/own_config.lua` | 两端（Game 部件） | 权威导出各席配置；访客用原版函数按配置重建本地英雄。 |
| `src/hack/hub_room.lua`、`world_night.lua`、`stock_boon.lua`、`stock_reward.lua`、`guest_boon.lua`、`seat_context.lua`、`seat_fields.lua`（P4 世界表英雄字段随席，`docs/seat-context.md` §11）、`down.lua`、`src/multiplayer/boon.lua` | 权威 | 各机制的原版适配，见各文件头。 |

## 热更新

dual/trio 的 `reload` 把改动的文件写进运行中的插件，加载器重跑 `main.lua` → `reload.lua`。候选模块图（含测试包）重新导入；`Game`、`Play`/`Client`、`Server` 的活对象换成新类，状态保留；访客帧管线在新加载的第一帧用 `src/migrate.lua` 迁移视图、本席、木偶、出门提示和门禁状态。只有 `main.lua`、`reload.lua`、`def.lua` 和依赖的修改需要重启。日志写 `[Hades2Together] Lua reloaded generation=N rebound=...`；候选校验失败写 `Lua load failed:`，旧代码继续运行。

## 边界

`tests/run.lua` 扫描 `src/`：除逐个登记的原版适配器（`hack/` 下的 Game 各部分与适配模块（含 `hooks.lua`、`down.lua`）、`client/guest.lua`、`client/local_seat.lua`、`dev/status.lua`、入口文件）外，不能出现 `CurrentRun`、`Path.Wrap`、`Path.Override`、`modutil`、`rom.game`、`rom.log`。
