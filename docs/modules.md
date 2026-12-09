# 模块

一个进程按 `config.role` 加载其中几层：`serve` 是不坐人的无头权威（D048/D049），`play` 是访客客户端（始终是访客视图，R1）。没有“权威兼席位”的角色（D060-5，P3 删除 `serve+play`）。

## 发行包与测试包（D029）

`thunderstore.toml` 只把 `src/` 打进发行包。测试专用的代码不在 `src/`：

| 包 | 内容 | 谁装 |
| --- | --- | --- |
| 发行包 `src/` | 下表各模块 | 玩家（Thunderstore / 启动器 `h2t`） |
| 测试工具集 `kit/*.lua` → 插件内 `kit/*.lua` | `kit/enemy.lua`：`enemy list\|lock\|unlock\|spawn`（锁怪定位、禁 AI/反击与测试刷怪）；`kit/teleport.lua`：`teleport <seat> <x>,<y>\|near <obj> [dist]`（测试席位传送）；`kit/own_input.lua`：分席 `own-input-<seat>.txt` / 共享 `own-input.txt` CLI 脚本输入；`kit/authority.lua`：`env kill-all\|keep-one\|cage\|wheel`、`enter F_Test\|F_Combat01`、`weapon`、`trait`、`wallet set` 等前态控制；`kit/npc.lua`：对话前态 `npc queue\|spawn\|bring\|list`；`kit/bossmp.lua`：`aggro force`、`effect`、`bossmp`；`kit/seatnav.lua`、`kit/legible_actions.lua`、`kit/canonical_invariant.lua`：`seatnav` 动作与不变量门禁（D126）；`kit/serialtrace.lua`：运行时执行轨迹（D076）；`kit/init.lua` 统一挂载到候选模块上 | 测试暂存环境，同时写 `config.testPackage = true`、`config.diagnostics = true` |
| 测试探针与准备脚本 | `tools/dual/authority-probe.lua`、`guest-probe.lua`、`stage_hub_quests.lua`、`tools/trace/view-probe.lua`；`tools/dual/god.lua`、`hits.lua`、`reset.lua`、`seatctx.lua`、`aim.lua`、`night.lua`、`tools/milestone/*` | 同上 |
| 离线测试辅助 | `tests/lib/loopback.lua`、`tests/lib/transport.lua`、`tests/lib/stock_world.lua` | 只在 `tests/` 里 |

命令与控制页对测试使用者不变（D037）：控制台用 `Console.extend` 接入包里的命令，控制队列把 Game 交给它们，`Menu.publish` 写 `Game:TestStatusLines()`。`tests/run.lua` 与 `tests/d136_constitution.lua` 机械检查 `src/` 里没有这些测试入口与任何 `.ps1` 遗留脚本。

## 常驻状态格式（热更新边界）

热更新只换类，活对象（席位记录、服务器连接、流、视图、本席、门禁、Game 实例）留在进程里。新旧代码必须能互读这些对象，否则热更新后每帧报错。

- 持有常驻对象的模块声明 `STATE_SCHEMA = <整数>`（现有：`hack/game.lua` = 3；`protocol/session.lua`、`multiplayer/dialogue.lua`、`net/tcp.lua`、`net/steam_transport.lua`、`client/ai_companion.lua` = 2；`authority/server.lua`、`authority/web.lua`、`multiplayer/cutscene.lua`、`multiplayer/party_voice.lua`、`net/steam_lobby.lua`、`client/play.lua`、`client/connection.lua`、`client/view.lua`、`client/own_seat.lua`、`client/guest.lua`、`client/party_voice_relay.lua`、`client/wallet_hud.lua`、`hack/guest_gate.lua`、`hack/seat_personal.lua` = 1）。**改了常驻对象的格式、新旧代码不能互读时，把该模块的版本加一**；只是新增字段、由 `migrate` 补齐的不用改。
- 协调器 `src/reload.lua` 把候选模块图里所有声明汇总成摘要（`路径=版本` 排序拼接，状态行用 8 位短 id），与正在运行的摘要不同就**拒绝这次热更新**：保留正在运行的一份，日志 `Lua reload refused: resident state schema changed (...)`，`H2TReload.refused` 加一（探针写 `schema=`、`refused=`）。只有重启能装入这些文件。
- 离线测试：`tests/reload.lua` 与 `tests/run.lua`（拒绝、计数、保留运行的一份、改回后照常热更新、排序摘要格式校验）。

## 发行包模块

| 路径 | 进程 | 职责 |
| --- | --- | --- |
| `src/main.lua`、`src/def.lua`、`src/manifest.json` | 全部 | Hell2Modding 入口与插件元数据：读配置，交给 `reload.lua`；热更新时重读 `Config.KEYS.reload` 可热改配置键。 |
| `src/reload.lua` | 全部 | 协调器：构建候选模块图并校验、门禁卸装、活对象换类（`rebind`）、每帧调度（控制队列、服务器网络步、`authWeb` HTTP 步、权威窗口名牌、访客帧管线）；常驻状态格式检查（本身不热更新）。 |
| `src/config.lua` | 全部 | 零魔法数配置 Schema（D126，6 组 122 项参数元数据、范围钳制 `Config.resolve` 与校验 `Config.validate`；详见 [parameters.md](design/parameters.md)）。 |
| `src/migrate.lua` | 全部 | 热更新的状态迁移：按新模块的 `new()` 补齐活状态缺的字段。 |
| `src/core/sjson_loader.lua`、`src/ui/strings.lua`、`src/ui/text.lua` | 两端 | SJSON 静态数据解析与多语言 UI 文本/字符串格式化辅助。 |
| `src/input/phi.lua` | 两端 | D137 Layer-1 语义玩家意图（`Phi`）规范化、本地设备/CLI 脚本段解析与边沿检测（零数字按键位掩码、零虚拟手柄依赖）。 |
| `src/protocol/` | 两端 | `messages.lua`（hello `view = 2`、snap2/ev2、D137 语义边界帧、roomReady、exitVote、talk、partyVoice）、`codec.lua`、`bin_wire.lua`（紧凑二进制帧编解码）、`net_budget.lua`（自适应快照预算）、`session.lua`（名册与席位记录）、`presence.lua`（D080 在线状态机：online/suspect/offline）。 |
| `src/net/tcp.lua`、`steam_transport.lua`、`steam_lobby.lua` | 两端 | 长度前缀非阻塞 TCP（`tcp-nodelay` 与最新状态优先发送队列）、Steam Networking Sockets P2P 传输层与 Steam Lobby 房间发现。 |
| `src/authority/server.lua`、`adjudicate.lua`、`net_traffic.lua`、`ring_log.lua` | 权威 | 接入与分席（D087：十字路口入座/夜中排队）、D137 Layer-2 语义边界帧裁决（`adjudicate.lua`：`E_POSE`、`E_ATK_FIRE`、`E_USE` 等）、每步把 `Game:ReadActors()` 投影成 snap2/ev2、网络流量统计（`net_traffic.lua`）与有界环形日志（`ring_log.lua`）。 |
| `src/authority/web.lua`、`web_ui.lua` | 权威 | D055 进程内置非阻塞 LuaSocket HTTP 状态与运维服务（`GET /`、内存直读 `GET /api/status`、与 CLI 共用 `Menu.execute` 的 `POST /api/cmd` 及 `partyVoice` HTTP 端点；[auth-web.md](auth-web.md)）。 |
| `src/authority/hub_stream.lua` | 权威 | D074/D076 持续状态串流与提交标记引擎：令牌桶控速、带期限/优先级调度与急需提交抢占后台预热、跨席共享世界单元编码去重缓存（`newSharedCache`）、聚合带宽紧迫度配额（`allocateBudgets`）；纯 Lua 无游戏/socket 依赖（[netflow.md](research/netflow.md)）。 |
| `src/multiplayer/mp_api.lua` | 两端 | D136 接口二（显式中心化 Multiplayer API 门面与统一 `Fallback` 兜底计数）：集中收拢所有原版单机引擎机制之外因多人联机额外新增的机制，与 `src/hack/` 及 `src/gameplay/` 严格分层。 |
| `src/multiplayer/nav_scatter.lua` | 权威 | D123 多人编队散射与无碰撞导航纯算法核心（有界连通域 Flood-Fill、Chamfer SDF、带约束二次优化散射、8 邻域防切角 A\* / Supercover LOS，零引擎依赖）。 |
| `src/multiplayer/barrier.lua`、`consensus.lua`、`room_sync.lua`、`exit_vote.lua`、`dialogue.lua`、`run_clear.lua`、`cutscene.lua`、`party_voice.lua` | 权威 / 两端 | 多人协同同步原语与纯状态机：通用全员屏障（`barrier.lua`）与共识投票（`consensus.lua`）、进房屏障（D036）、跨图投票（D039）、共享对话状态与选项投票（D056/D057/D075）、每席结算画面关闭（D061-2）、锁操作过场/播片全局同步屏障（D093）、文本带宽小队语音/实时字幕路由（D114/D128）。 |
| `src/multiplayer/aggro.lua`、`enemy_scale.lua`、`camera.lua`、`shares.lua`、`boon.lua` | 权威 / 两端 | 多人战斗与奖励分摊纯规则：多席敌人仇恨目标选择（D047 P5）、按在线人数缩放敌人血量/伤害系数（D058-7/D086）、全员同屏包围镜头计算（D047 P5）、每席房间奖励份额账本（D001/D025）与多席并发祝福选择/认领状态机。 |
| `src/multiplayer/seat_config.lua`、`seat_wallet.lua` | 两端 | 本席配置版本与本地特质构建（审计 B #1）；每席钱包同步状态与 `own.wal` 发送规则。 |
| `src/multiplayer/seat_state.lua`、`world_merge.lua`、`closure.lua` | 两端 | 个人/世界/派生分区表（extract/compose/diff/apply/chunk/commit/digest，`docs/perseat.md`）；可交换世界键（D070 第 2 类：sum/max/union/once）的快照与增量归约；玩家个人闭包跨世界携带与剥离（D088）。 |
| `src/gameplay/credits_time.lua`、`mainline_choices.lua`、`presentation_effects.lua`、`talk_effects.lua`、`talk_lines.lua`、`value_graph.lua` | 权威 / 两端 | 原版单机脚本静态元数据与纯数据序列化：片尾滚动时间表、主线对白选择与送礼档位清单（D063/D064）、无头演出下沉原语表（D078/D079）、叙事行函数读写分类表（D075）、`TextLines` 遍历器与通用图序列化（`h2t-graph 2`，D083）。 |
| `src/hack/game.lua`、`game_util.lua`、`hooks.lua`、`task_alias.lua` | 游戏进程 / 权威 | Game 类组装（`Game.PARTS` 并入 Game、`Install`、`Step`、`OnMap`）、通用小工具、有序可卸载原版函数包装注册表（审计 A X5）及 `TaskAlias` 运行时原版函数轨迹别名（D076）。 |
| `src/hack/h2t_save.lua`、`shot_guard.lua`、`auth_sink.lua`、`headless_audio.lua` | 权威 / 全部 | 独立 H2T 权威存档与校验恢复（`h2tsave.cur`，严格隔离 `Saved Games`，D083）；D040 截图守卫（字节补丁拦截 `App::RequestScreenshot` 保护真实 `Saved Games`）；无头权威视觉下沉（`auth_sink.lua`）与 `/DisableAudio=true` 语音语义桩（`headless_audio.lua`）。 |
| `src/hack/seat_context.lua`、`seat_context_game.lua`、`seat_fields.lua`、`seat_personal.lua`、`seat_bind.lua`、`seat_block.lua`、`seat_use.lua`、`seat_nav.lua`、`teleport_action.lua` | 权威 | 席位上下文交换核心（D047，`CurrentRun.Hero` 与世界英雄字段随席切换）、个人分区唯一写入口 `applyOps`、单位绑定（`SeatHero`/`SeatWorld`）、逐席输入锁定账本（`seat_block.lua`）、逐席交互分发（`seat_use.lua`）、D123 多席防重叠编队导航适配器（`seat_nav.lua`）与标准传送动作（`teleport_action.lua`）。 |
| `src/hack/input_route.lua` | 权威 | D137 无虚拟手柄逐席语义边界帧路由（`RouteBoundary` → `authority/adjudicate.lua`）、回执与交互触发。 |
| `src/hack/actors.lua`、`room_track.lua`、`world_view.lua`、`own_config.lua`、`aggro.lua`、`camera.lua`、`enemy_scale.lua`、`seat_world.lua`、`seat_down.lua`、`down.lua` | 权威 / 两端 | 英雄/敌人/房间 snap2 投影、地图加载跟踪、原版事件采集、各席配置导出与重建、仇恨/镜头/人数缩放适配、世界事件全员扇出（D081）及倒地/团灭规则与钩子（D026/D061-3/D080）。 |
| `src/hack/reward.lua`、`reward_kinds.lua`、`stock_boon.lua`、`stock_reward.lua`、`guest_boon.lua` | 权威 | 每席奖励类型判定、祝福选择与认领、`UseLoot` 钩子及原版奖励适配。 |
| `src/hack/exit_door.lua`、`room_sync_hook.lua`、`run_clear.lua`、`cutscene.lua`、`dialogue.lua`、`quest_log.lua`、`flashback.lua`、`credits.lua`、`world_night.lua` | 权威 | 跨图投票、进房屏障等待、每席结算画面接管、D093 过场全局同步屏障、共享对话钩子、命运清单（`quest_log.lua`）、克洛诺斯回忆房（`flashback.lua`）、片尾滚动（`credits.lua`）与夜晚循环适配。 |
| `src/hack/hub_mode.lua`、`hub_room.lua`、`hub_claim.lua`、`hub_talk.lua`、`world_purchase.lua`、`team_gift.lua`、`world_clock.lua`、`seat_uplink.lua`、`closure_link.lua` | 权威 | 十字路口本地模式状态签发（D068）、世界排他申请（`hub_claim.lua`：收获/种植/誓约台租约/走时）、营地对话同步、全员付费世界购买、团队送礼、世界时钟（花园/大釜/逐席邮箱）与个人增量/闭包接收。 |
| `src/hack/guest_gate.lua`、`guest_gate_status.lua`、`puppet.lua`、`nameplates.lua` | 访客 / 权威窗口 | 访客默认拒绝门禁（D040）与诊断行；远端木偶渲染；席位名牌与本席箭头。 |
| `src/dev/console.lua`、`bridge.lua`、`status.lua`、`src/hack/menu.lua` | 权威 / 游戏进程 | 控制队列（`commands.txt` → 控制台 → Game）与 `status.txt` 状态写出。 |
| `src/client/play.lua`、`connection.lua`、`guest.lua`、`predictor.lua`、`own_seat.lua` | 访客 | 连接与 `MpApi` 发送网关白名单（D040/D136）、可热更新访客帧管线（`guest.lua`）、D137 客户端本地移动/攻击预测与边界帧生成（`predictor.lua`）及本席纠偏/原生 `Unit::Move` 导航（`own_seat.lua`）。 |
| `src/client/view.lua`、`present.lua`、`hub_local.lua`、`seat_uplink.lua`、`closure_file.lua`、`appearance.lua` | 访客 / 两端 | snap2 插值与推导、十字路口本地游玩模式与他席木偶（D068/D074）、本席个人增量上行、个人闭包本地持久化（拒绝 `Saved Games`，D088）与 D120 席位外观贴图/描边。 |
| `src/client/boon_menu.lua`、`boss_bar.lua`、`dialogue_view.lua`、`talk_local.lua`、`exit_prompt.lua`、`run_clear_view.lua`、`cutscene_view.lua`、`cutscene_play.lua`、`room_intro.lua`、`story_view.lua`、`down_notice.lua`、`wallet_hud.lua`、`net_hud.lua`、`party_voice_relay.lua`、`voice_subtitles.lua`、`ui_helper.lua`、`guest_ui.lua` | 访客 | 原生祝福菜单、Boss 血条、共享对话视图与私密本地对话（`talk_local.lua`）、出门投票提示、结算画面、过场跳过提示与非阻塞过场回放（`cutscene_play.lua`）、进房演出只读投影（`room_intro.lua`）、回忆/片尾呈现、倒地提示、本席钱包 HUD、网络 RTT/带宽 HUD（`net_hud.lua`）、`partyVoice` 文件中继与金色实时字幕（`party_voice_relay.lua`/`voice_subtitles.lua`）、UI 辅助与 H2M ImGui 调试面板。 |
| `src/client/agent_bridge.lua`、`bridge_io.lua`、`bridge_ui.lua`、`bridge_observe.lua`、`ai_companion.lua` | 访客 | D135/D107 纯玩家视角外部 AI Agent 生产级 IPC 桥接（仅在 `config.aiCompanion == true` 且目录不在 `Saved Games` 下时启用）：路径守卫与零依赖 JSON/原子文件 I/O（`bridge_io.lua`）、活动界面/命运清单/NPC 对话只读提取与原生界面点击滚动（`bridge_ui.lua`）、视口裁剪 `player-observe.json` 导出与局部地形网格烘焙（`bridge_observe.lua`）、`own-input.txt` 语义输入采样与模态文件 RPC 协调（`agent_bridge.lua`），以及无外部驱动时的内置 AI 同伴兜底控制器（`ai_companion.lua`）。 |

## 热更新

加载器重跑 `main.lua` → `reload.lua` 时，候选模块图重新导入；`Game`、`Play`/`Client`、`Server` 的活对象换成新类，状态保留；访客帧管线在新加载的第一帧用 `src/migrate.lua` 迁移视图、本席、木偶、出门提示和门禁状态。只有 `main.lua`、`reload.lua`、`def.lua`、依赖或 `STATE_SCHEMA` 版本变更需要重启。日志写 `[Hades2Together] Lua reloaded generation=N rebound=...`；候选校验失败写 `Lua load failed:`，旧代码继续运行。

## 边界

`tests/run.lua` 扫描 `src/`：除逐个登记的原版适配器（`hack/` 下登记的 Game 部件与适配模块、`multiplayer/seat_state.lua`、`multiplayer/world_merge.lua`、`input/phi.lua`、`client/guest.lua`、`client/hub_local.lua`、`client/talk_local.lua`、`client/appearance.lua`、`client/cutscene_play.lua`、`client/room_intro.lua`、`client/story_view.lua`、`client/boon_menu.lua`、`client/boss_bar.lua`、`client/dialogue_view.lua`、`client/run_clear_view.lua`、`client/wallet_hud.lua`、`dev/status.lua` 及入口文件 `main.lua`/`reload.lua`/`def.lua`/`config.lua`）外，其余规则、协议、网络与纯玩家桥接模块（如 `client/agent_bridge.lua`、`bridge_io.lua`、`bridge_ui.lua`、`bridge_observe.lua`）一律不得出现 `CurrentRun`、`Path.Wrap`、`Path.Override`、`modutil`、`rom.game`、`rom.log`。
