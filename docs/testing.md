# 测试原则（用户决定 D035/D037/D038/D042/D053，所有任务必读）

游戏状态是一个闭包，每个行为都是对状态的一次改变。测试只做一件事：

**前态 + 一个状态转移动作 + 读回后态是否符合预期。**

**总原则：测试的正交性。** 一个测试只检验一个行为；被测行为以外的一切（清场、受伤、站位、见神、对话、奖励出现……）都不靠其他行为产生，而由 CLI 直接写成前态或从检查点恢复。这样每个测试的失败只可能来自被测行为本身，下面各条都是这一原则的具体化。

1. **前态只用 CLI 直接写入，或从检查点恢复。** 不用任何不稳定过程造前态：不让 bots 打怪来清场，不让怪打玩家来扣血或致死，不等对话播完。
   - 要清场：CLI 清怪。要玩家受伤/倒下：CLI 扣血或 CLI 杀死该席。要奖励出现：CLI 指定奖励并清场。
2. **测试是针对性的。** 与被测对象无关的过程在前态里排除。例：测领奖时前态写入“已见过该神”，不出首次见神对话；只有测对话本身才打开对话。
3. **携带/跨房测试从“已持有”的前态出发。** 例：英雄持有祝福 → CLI 换房 → 读回。
4. **动作只有一个**，通过 CLI 触发原版入口。GUI 只需调用同一函数（D037）。
5. **不用固定等待。** 一律带超时轮询状态变化（`trio wait ...`），超时也打印读回（D053）。产品代码同理（D079）：除超时保护外不能用时间作为动作判据，要么轮询状态要么接收通知。
6. **验收以数据读回为准**（权威 + 各访客），截图/视频只是附件（D038）。
7. **每次实机跑都录像发布**，失败也发布（D042）。展示页的标题与说明一律用**中文**书写（代码名、地图名、数值可保留原文），`publish.py` 会拒绝非中文的简述（用户要求，2026-12-02）。
8. bots 只用于被测对象就是战斗本身的时候。**位置同理**：不测走动时，角色位置用 CLI 直接传送（`trio teleport <席> <x,y>|near <对象>`），不要用输入模拟走到目标附近；只有被测对象就是移动/预测本身时才用 `trio input`（用户要求，2026-12-02）。
9. **访客相关的跳转必须读回访客端实际呈现**，不只读权威或快照数据：至少木偶数 >0、`viewGuard errors` 增量为 0、本席误差在阈值内（`view-status.txt`）。purge-1 的回归（访客每帧报错、不画任何木偶）就是因为只读了权威端而漏掉。

## 发行包与测试包（D029）

发行包只有 `src/`（`thunderstore.toml`）。测试前态命令与诊断都在测试包或开关后面，dual/trio 的 `prepare`/`reload`（`tools/dual/plugin.ps1`）自动装上：

- `tools/testpkg/` → 插件内 `test/*.lua`，`config.testPackage = true`：`env kill-all`、`enter F_Test|F_Combat01`、访客 `own-input.txt` CLI 输入（`trio input`）。没装测试包的进程对这些命令回 `ERR unknown command`。
- `config.diagnostics = true`：访客写 `view-status.txt`（视图、本席、木偶、门禁读回）。发行默认关。
- 测试探针（`tools/dual/*-probe.lua`、`dual_*.lua`、`tools/milestone/*`）照旧插在暂存副本里。

文件清单见 [模块](modules.md#发行包与测试包d029)。

## 附录：测试同样遵守 D079（时序与顺序清查，flaky 任务）

**规则。** 测试代码与它调用的测试工具同样不能用时间判断“完成”：等别的进程/线程/替身时，等它给出的显式信号（回执文件、就绪标记、状态读回、stderr 里的一行、进程退出），超时只做保护，长到负载下不会误触（≥30 s），超时时打印对方状态。替身（fake）要按请求次数推进状态，不按毫秒。比较由 `pairs`/哈希/目录遍历得到的集合时先排序或按集合比较；从这种遍历里“取第一个/最后一个”时按排序后的键取，或断言只有一个。时长断言只能是下界（负载只会让它变长），上界改为检查被测对象自己记录的计划值。

**负载复跑。** `python tests/all.py --stress N [--rounds R] [-k 名字]...`：选中的每个测试同时跑 N 份、所有选中测试一起跑，共 R 轮（默认 3），每一份每一轮都过才算过。单跑能过、在自己的副本旁边失败的测试就是在等时间而不是等信号。`-k` 可重复（任一匹配）。

**负载结果（flaky 任务，同一选择：trio_milestone、trio_boss、trio_lock、trio_presence、dual_fastloop、python/unittest、lua/run、lua/hub_party）。** 未改的基底 10 份并行 ×2 轮失败 39 次（trio_lock 14、trio_boss 10、trio_milestone 8、python/unittest 7）；改后 20 份并行 ×2 轮（每轮 200 个进程同时跑）0 失败。3 份并行 ×3 轮负载太轻，基底也全过，复现时序问题用 `--stress 10` 以上。

**已改（根源均为第 3 类：实现用时间代替信号）。**

| 位置 | 原来 | 现在 |
| --- | --- | --- |
| `tests/trio_milestone.ps1` 替身服务器 | `Start-Job` 后直接发请求；替身寿命固定 90 s；另起一个 job 睡 800 ms 后写入 `Late`，再断言 `ms >= 500`；`trio wait` 的每次读回只等 2 s（全量负载下 `no reply in 2000 ms`） | 共用 `tests/lib/fake_responder.ps1`：替身写 `responder-ready.txt` 后测试才继续，测试写 `responder-stop.txt` 才结束（无固定寿命），每个请求记入 `responder-log.txt`，失败时打印 job 状态、最近请求和通道里未读的内容；`Late` 由替身在第一次读回之后记为 true，断言 `polls == 2` |
| `tests/trio_boss.ps1` 替身守卫 | 阶段在伤害后 300 ms 才变、结算画面 400 ms 后才接受输入、关后 200 ms 才消失；访客视图由另一个 job 每 50 ms 写一次；寿命 120 s；`--timeout 1/3`；断言 `stageMs >= 200`、`ms >= 150` | 替身按读回次数推进（第 2 次状态读回才换阶段、前两次关闭请求被拒、关后第 1 次读回才消失），访客视图在每次回复之前写好；断言改为 `stagePolls >= 2`、`tries == 3`；`trio wait boss` 保护超时 60 s |
| `tools/trio/state.ps1` `Invoke-TrioState`、`tools/trio/wait.ps1` `Get-TrioStateValue`、`tools/trio/boss.ps1` `Invoke-TrioBossLine`/`Test-TrioBossCondition` | 每次读回 2 s / 5 s 超时，一次慢回复就让整个 `trio wait` 失败 | 回执是完成信号，超时 30 s 只防探针不在；`trio boss phase` 回读 `stagePolls` |
| `tools/trio/state.ps1` `Invoke-TrioState` 文件通道、`tests/lib/fake_responder.ps1` | 写 `dual-state-control.txt`、读回执文件时若另一进程（杀毒/索引打开新文件、对方正在改名）短暂占用，直接抛 “being used by another process”，测试的 `Fails` 断言因此拿到别的错误（20 份并行时出现） | 共享冲突当作“还没好”，在 30 s 保护内重试；替身读取/删除取走的控制文件同样重试；`Fails` 不匹配时打印实际错误 |
| `tests/trio_lock.ps1` | 两个并发 reload 靠假 reload 的 2.5 s 重叠；持锁命令 `Start-Sleep -Seconds 4/2`，第二个 PowerShell 启动慢于 4 s 时锁已释放；`Wait-Lock`/看门进程 15–20 s | 假 reload 等测试的 go 文件（`H2T_TRIO_FAKE_RELOAD_GO`，`tools/trio/trio.ps1`），一方被拒结束后才放行；持锁命令等 go 文件；`--wait` 的一方在 stderr 说出 `waiting up to` 之后才放持有者；保护超时 90–120 s |
| `tests/trio_pool.ps1`（lead 补充） | holder 的信号是显式的（持锁后执行的命令写 `holding*.txt`），但 `Wait-File` 只等 30 s，高负载全量里 PowerShell 启动+放置+取锁更久，测试在 holder 拿锁前就检查锁；waiter `--wait 60`、`WaitForExit` 30/60 s；`finally` 里 `Start-Sleep 500` 后删目录 | 等 holding 文件或 holder 退出，保护 180 s，失败时打印 holder 的 stdout/stderr；`--wait 300`、`WaitForExit` 180 s；`finally` 等 holder 退出再删 |
| `tests/trio_presence.ps1` | “立刻”= 墙钟 < 5 s | 计数：reload 的轮询暂停经测试替身，断言只暂停 1 次（第一次读回就结束） |
| `tests/dual_fastloop.ps1` | `Start-Sleep 20 ms` 让两次 `dual_build.lua` 的 UtcNow 时间戳不同（同一时钟刻度内就会失败） | 每次同步用不同的 build 名，内容必然不同 |
| `tests/test_dual_latency.py`、`tools/dual/latency.py` | 端口先绑后放再交给中转（并行时被抢）；设置后固定睡 0.5 s、3 s 后不断言；实测往返上界（20/125/185 ms）；状态文件非原子写 | 中转 `--listen 0` 自己绑端口并在状态文件里报出；设置后轮询状态文件直到出现新设置并断言；上界改查中转自己记录的计划延迟（`upDueMaxMs`/`downDueMaxMs`，种子固定、确定），实测往返只留下界；状态文件先写 `.part` 再改名 |
| `tests/reload.lua` | 首次握手只 poll 一次；`untilSeen` 真实时钟 3 s；等到木偶出现就断言本地英雄已对齐（对齐在另一帧，20 份并行时晚一帧） | 握手轮询到 `playerId` 出现；木偶与对齐两个条件一起等；保护超时 30 s |
| `tests/hub_party.lua`（luasocket 场景） | `pumpUntil` 2 s | 30 s |
| `tests/hub_claim_stock.lua` | 用 `pairs` + `break` 选种子与结果（每个进程哈希顺序不同，选中的种子不同） | 按排序后的键选第一个 |
| `tests/reward_cli.lua` | `pairs(RoomRequiredObjects)` 的最后一个当作奖励 | 断言恰好一个并取它 |

**查过、无需改。** 纯 Lua 离线测试（dialogue、exit_vote、netfix、presence、room_sync、world_view、guest_trace、guest_view、tcp、input_edges 等）用测试自己推进的假时钟与模拟套接字；`os.clock` 只用于打印基准；`pairs` 结果在比较前已排序的（guest_gate_fix、guest_gate_retail、hub_local、hub_stock、lang、night_stock、own_config、seat_block_stock、seat_gift、seat_world_buy、seat_personal、rw_trace）；`trio_pool.ps1` 已在上一轮改为 go 文件与 stderr 信号；`test_media_obs.py` 的 `time.sleep` 被替换为空操作；`trio_savedgames.ps1` 比较内容不比较时间；`dual_mouse.ps1`、`trio_health.ps1` 无墙钟依赖。

**留下的低风险点（未改，记录在此）。**
- `tools/dual/dual.ps1` `Read-DualText`：共享冲突只重试 100 ms，之后返回空（调用方当作“还没有数据”继续轮询，所以不是完成判据；单次读回的调用方会看到空值）。
- `tests/reload.lua` 的模组按真实 `now` 轮询，在线状态的 suspect（3 s）/offline（10 s）阈值随墙钟走；机器停顿 3 s 以上时一席可能短暂 suspect。现有断言不读在线状态，所以不影响结果；要彻底去掉需要给 reload 测试注入假时钟。
- `tools/bots/bots.py` `_replace`：访客占用 `own-input.txt` 时重试 100 ms 后丢弃这一帧输入（计 `failures`）。这是实时输入的设计（下一帧再写），不是完成判据；`tests/test_bots.py` 只在杀毒/索引长时间占用文件时受影响。

### 产品代码按 D079 收口（flaky 第二段，lead 2026-12-02）

| 位置 | 原来 | 现在 |
| --- | --- | --- |
| `src/hack/guest_gate.lua` 访客隐藏的本地生成物件 | `thread(wait(0.02); Destroy)`：用时长等原版调用方用完 id | 下一个访客帧销毁（`Gate.frame`，`client/guest.lua` 每帧调用；帧计数是信号，不是时长）；读回 `gateLocal ... pendingDestroy= frame=`；离线 `tests/guest_gate_fix.lua` |
| `src/authority/input_edges.lua` 按键转变等原生回执 | 等满 `Edges.WAIT` = 0.5 s 就当作已采样，提交下一个 | 只有回执放行；超过 0.5 s 计一次 `timeouts`，继续等；回执永远不来时由采样器自己的重置放行（序号回退或 `Edges.reset`：丢弃过期的中间状态，计 `resets`/`expired`），不用时间；离线 `tests/input_edges.lua` |
| `src/authority/room_sync.lua` 进房屏障 | 服务器 2 s 没有步进就以 `server idle` 放开（权威卡顿会提前放开） | 玩家服务器关闭时由信号放开（`Server:close` → `RoomSync.closed`，`server closed`）；`server idle` 只作保护，`config.roomSyncIdleSeconds` 默认 30 s；读回 `roomSync ... idle=`；离线 `tests/room_sync.lua` |
| `src/net/tcp.lua` 连接、`src/client/play.lua` 欢迎 | 连接 2 s、欢迎 4 s 写死 | `config.connectSeconds` 默认 10 s、`config.welcomeSeconds` 默认 20 s，都只做保护；离线 `tests/tcp.lua` |
| `tools/dual/dual.ps1` `Read-DualText` | 共享冲突重试 100 ms 后返回空（和“没有数据”混在一起） | 文件不存在 = 没有数据（`$null`）；共享冲突在 10 s 保护内重试（`-GuardSeconds`），仍读不了就抛出（读失败）；离线 `tests/trio_milestone.ps1`。注意：Windows PowerShell 5.1 里带类型的多个 catch 子句在同一进程的后续调用中返回了 `$null`（未定位到具体写法），所以改为单个 catch 自己判断异常类型 |
| `tools/trio/wait.ps1` `Invoke-TrioControl` 与 `trio.ps1` 的 27 个调用 | 写 `commands.txt` 遇共享冲突直接失败；动作等回复 5/10/15 s | 写入在保护期内重试；动作保护 30 s；`trio wait` 条件里的短超时保留（没回复 = 本次未满足，wait 按自己的截止时间继续轮询） |
| `tests/reward_cli.lua`、`tests/all.py` | 一次 600 s 卡死没有现场 | 测试内看门狗（保护 90 s）打印 Lua 调用栈、RNG 种子、本进程哈希顺序；`all.py` 超时时报告进程 CPU 的变化（增长 = 忙循环，不变 = 卡在 Lua 之外）并保留已有输出；reward_cli 单测超时 300 s |

**约定（lead，flaky）。** 访客隐藏的本地物件在下一个访客帧销毁：原版调用方在同一任务里 `wait` 之后再用这个 id 不安全（物件可能已被销毁，旧的 0.02 s 同样如此）；目前没有这样的原版路径，以后发现时用该任务结束作信号，不加长等待（注释在 `hack/guest_gate.lua`）。

**保留（有理由，不是完成判据）。**
- `src/client/talk_local.lua` `TalkLocal.CLOSE_WAIT = 0.3`：原版 `CloseDialogScreen` 在 `_Out`/`_Exit` 之后 `waitUnmodified(0.1)` + `waitUnmodified(0.2)`（NarrativeLogic.lua 266-282），属于 D079 澄清里“原版规则的游戏时间”，照原版呈现。
- `src/client/own_seat.lua` `Own.STEADY = 1.0`：“玩家空闲”的语义定义（脚本结束且 1 s 无输入为稳态，用于稳态误差读回），不是某个动作完成的判据。
