# serialcheck：运行时执行轨迹与可串行化检查器（D076）

D071 的正确性标准是可串行化：多人并行执行的结果必须等于所有行为在权威上按某个串行顺序执行的结果。D076 要求用执行轨迹 + 冲突（优先）图检查 bug。本文定义运行时轨迹（测试包 `tools/testpkg/serialtrace.lua`）、检查器 `tools/research/serialcheck.py` 的四类违例、读集的盲区，以及实机用法（`tools/trio/live-serialcheck.ps1`）。

## 1. 运行时轨迹（测试包，默认关）

**行为**：权威在某席上下文里运行的一段原版工作：
- 席位作用域：每次 `SeatContext.scoped`（`InSeatContext`、祝福抽取与授予、席位 use、世界购买、敌人选目标、伤害作用域……），以及在这种作用域里起的线程；
- 任务：在席位上下文里开始的原版任务（引擎触发或 `thread()`，席位上下文在 `resume` 处切换的那些：敌人 AI、抓取、出口解锁……），`where = task:trigger|task:thread`。

- 访客（hub 本地模式，`serialtrace guest <席> on`）：本地模式期间开始的每个原版任务（经访客门禁的注册表挂 `resume`），席位为本席；每个上行批次（`SeatUplink.send`）是一个 `Uplink.send` 行为，写集即它发出的个人与可交换增量操作。
- 权威的 hub 部分：申请的判定（`HubClaim.judge:<kind>`，按到达顺序读地块）、上行的归约（`Uplink.apply`：该席的个人操作与可交换增量，提交位置 +1，事件 `uplink {seat, v, pos}`）。

**行为的身份**：行为按它运行的原版函数命名。H2T 把原版函数包一层再交给 `thread()`/席位作用域的地方（`ThreadInSeatContext` 的个人保持、对话的任务标记与对白行函数、全员入口标记、hub 申请的收获/种植任务、钩子链的每一环——story 的闪回把钩子的 `nextFn` 交给席位作用域——以及任务日志的完成条件检查）在包装处用 `hack/task_alias.lua` 的 `TaskAlias.wrap(wrapper, inner)` 显式声明；记录器只查这张表，查不到就用 debug 名（`文件:行`），不猜。新增的包装点漏了声明，按名字找行为的测试会直接失败。

**事件参数**：引擎触发（`dispatch`）的 `triggerArgs` 与原版 `Damage(victim, args)` 的 `args` 是为这次事件新建的参数，处理函数会改它（`OnUnitCollision` 写 `AttackerName`）、传给它起的线程；它们不是状态，不算“参数表被改写”的盲区（第 1 段 L2 的 372/422 大多是这类）。

**静默**：一个函数连续 50 个行为都没读写任何键（访客载图时成千个 `OnSpawn` 触发），之后不再给它开片段（计 `quiet`）；没读写的行为不占上限、不进转储（计 `emptyActions`）。

行为在 `wait` 之后的后续片段、它再起的线程都算同一个行为。席位 = 作用域/任务的英雄所属席（没有主语的世界任务算代表席）；段 = 当时的房间（D072）。长时间运行的任务（AI、跟随循环）只记前 `slices` 个片段（默认 100），之后不再记录，标 `long`。

**片段（slice）**：行为不让出地运行的一段。行为开始或其协程恢复时打开，在下一次 `wait`/`waitUnmodified`/`waitUntil`、开始嵌套行为或线程、行为结束时关闭。同一时刻最多一个片段打开（Lua 单协程），所有记录只在片段打开期间发生，片段外原版与 H2T 看到的都是真表。

**读集**：片段打开时 `GameState`、`CurrentRun`（以及被访问到的第一层散列表、各单位的 `ActiveEffects`）被“挖空”：表还是原来那个对象（身份不变——实机第 3 轮用代理对象时，H2T 代码在片段里取到的 `g.CurrentRun` 代理与真表不相等，导致席 2 的绑定被退役），条目暂存到影子表，表上挂元表记录每次访问；片段关闭时条目放回（片段内 `rawset` 的条目优先）。已有元表的表不挖空。原版的 `next`（`IsEmpty`、`DeepCopyTable`）在片段内换成能走影子表的版本。粒度：
- 顶层键：`GameState.X`（标量）记为表 `GameState.X`、键 `*`。
- 第一层散列表：`GameState.X[k]` 记为表 `GameState.X`、键 `k`；更深的读计为对 `X.k` 的读（与 `tests/lib/rw_trace.lua` 同一粒度）。
- 数组（`[1]` 非空，原版会 `table.insert`：Lua 5.2 的 table 库走原始操作，挖空的表会被写坏）、`CurrentRun.CurrentRoom`、单位表：整表粒度（键 `*`），不挖空。
- 空表：按键比较写入，但不挖空（它可能变成列表），读记为整表读。
- 单位的 `ActiveEffects`（各席英雄与 `ActiveEnemies`）：挖空，键级读写，`kind = effect`；英雄的记为 `Hero.ActiveEffects`（个人，属主为该英雄的席），敌人的记为 `Unit.<名>#<id>.ActiveEffects`（世界互斥、本图可达）。
- `pairs`/`next` 遍历散列表：整表读，记读到的提交位置。

**写集**：片段内第一次触及的顶层键先留一份前像（散列表只记键集合，条目在片段第一次读写它时才编码；整表与标量编码，表编码到第 3 层），片段关闭时与现值比较，得出表+键粒度的写（含旧值→新值的摘要，供检查 2 类写法）。行为之后的片段会重新复制它触及过的整表键与表条目（行为可能跨 `wait` 持有局部引用）。表参数若是 `GameState`/`CurrentRun` 的第一或第二层（如花园地块），开始时就触及并记一次读。

**个人键的属主**：行为片段内 `GameState` 里装的是哪一席的个人分区（`seat_personal` 的 `P.owner`）。正常时等于行为的席；`serialtrace fault personal on` 关掉个人分区切换后，席 2 的行为会写到席 1 的分区里（第 5 节的故意违例）。

**版本**：每个键记住最后写它的行为（`<进程>#<id>`）或 `init`；读到/覆盖的值若不是该写者留下的（片段外的未追踪代码改过），记一个 `ext:<n>` 版本（没有写者的版本）。整表读记 `pos:<P>`：权威的提交位置 P（每个有写入的片段关闭时 +1）。访客的读以它装入的版本为底：`ver:<席>:<v>`（权威给该席串流/提交的版本 v；权威在每次版本关闭与提交时记 `publish {seat, v, pos, committed}`，开轨迹时把已串流的版本记为位置 0）。访客装入（install/reinstall/mirror）时重置键的写者，但尚未上行的本地写保留（reinstall 会把它们重放在新状态上）。访客本地行为随下一个上行批次提交：`commit = upl:<席>:<v>`，经权威的 `uplink` 事件换成位置；检查器把权威 `Uplink.apply` 对某键的写当作访客该批次写的提交（同一版本线，不是并行的两个版本）。

**故意违例开关（测试用）**：`fault personal on`（权威：关掉个人分区切换）；`fault commit on`（访客：不等提交标记就装入串流完的版本，D074 的提交校验关掉，装入事件记 `committed=false`，之后读到的该版本键带 `uncommitted`）；`fault claims on`（访客：收获不再转为申请，访客自己跑原版 `UseGardenPlot`，本地直接写互斥地块，D069-2 的申请关掉）。

**同步点**：权威换房时记一个 `barrier` 事件（`RoomEnd:<旧房>`，段 `[旧, 新]`，D067）；hub 汇合完成（`hubMergeDone`）记 `HubMerge#<id>`（D072）。段：hub 里为所在图（`CurrentHubRoom`，访客载图期间取已提交状态的图），否则为当前房间。

**截断**：每段最多记 `cap` 个行为（默认 2000），其余计入 `truncated`；`include=`/`exclude=` 按行为名（Lua 模式）过滤。开销读回：`slices`、`ms`、`maxMs`（`serialtrace status`）。

H2T 自己的簿记模块（`SeatState`、`seat_personal`、`seat_fields`、`seat_context` 除 `scoped`/`onResume` 外）用原始 `next`/`rawget` 遍历：它们的函数在行为内被调用时片段暂停（关闭再打开，表放回），始终看到装满的真表；它们的写是 H2T 的，不算行为的原版写。记录器自己从不让游戏线程报错：意外留下的片段被丢弃并计数（`stale`）。

### 1.1 盲区（报告与页面里单列“读集不完整”）

- 片段开始前取得、参数扫描也找不到的引用（上值、不在 `GameState`/`CurrentRun` 里的表参数）：标 `args`。
- 其他单位（非本席英雄）的 `ActiveEffects` 以外字段（生命、位置）：单位参数不是本席英雄时标 `unit`。
- 本席英雄自己的 `ActiveEffects` 以外字段：个人状态，不能给两席排序，不标。
- `GameState`/`CurrentRun` 以外的全局（`MapState`、`SessionState`）：不在分区表里，不追踪。
- 遍历顶层 `GameState`/`CurrentRun`：标 `iterRoot`。
- 长时间运行的任务超过片段上限后：标 `long`。
- 片段内对挖空表的 `rawget`/原始 `next`（H2T 未暂停的代码）看到的是空表：不在读集里。

检查器把这些行为在报告里单列（“读集不完整的行为”），页面节点说明里也写明；盲区里的读不在冲突图里，所以“无违例”只对完整的部分成立，不能当作这些行为无冲突。

### 1.2 命令

```
trio serialtrace on [run=<名>] [cap=<n>] [slices=<n>] [tasks=on|off] [include=<模式>] [exclude=<模式>]   # 新轨迹，装钩子
trio serialtrace pause | resume        # 钩子保留，暂停记录（行为之间的 CLI 前态）
trio serialtrace status                # actions pos slices ms maxMs truncated stale segment open copyMs(前像最贵的三张表)
trio serialtrace dump <目录>           # 服务器写 serialtrace-authority.json 并拷到 <目录>
trio serialtrace fault personal on|off # 测试用故意违例：关掉个人分区切换
trio serialtrace off                   # 卸钩子
trio serialtrace guest <1|2> on [..] | pause | resume | status | off | fault commit|claims on|off   # 访客（经测试探针）
# dump <目录> 同时转储有轨迹的访客：serialtrace-guest<席>.json
```

## 2. 轨迹文件

```json
{"format": "h2t-serialtrace", "version": 1, "host": "authority" | "guest:<席>", "seat": null | <席>,
 "run": "<名>", "source": "...", "cap": 2000, "truncated": {"<段>": n}, "stats": {"slices", "ms", "maxMs", "actions"},
 "actions": [{"id", "seq", "name", "seat", "segment", "where", "pos", "owner", "partial": ["args", "unit", ...],
              "class": 1|2|3 (可选，声明的分类), "checked": true (可选，提交时校验了读版本),
              "commit": "pos:<P>" | "ver:<席>:<v>" (访客本地行为被权威提交的位置，可选),
              "reads":  [{"table", "key", "part", "merge", "reach", "layer", "kind", "owner", "saw": <版本>, "uncommitted": true (可选)}],
              "writes": [{"table", "key", "part", "merge", "reach", "layer", "kind", "owner", "base": <版本>, "old", "new", "pos"}]}],
 "events": [{"ev": "barrier", "name", "label", "desc", "segments", "pos"},
            {"ev": "publish", "seat", "v", "pos"}]}
```

版本：`init`、`<host>#<id>`、`pos:<P>`、`ver:<席>:<v>`、`ext:<n>`。`old`/`new`：标量原样，表为 `{"keys": [真值键], "n": 条目数}`。

## 3. 检查器

```
python tools/research/serialcheck.py <轨迹.json>... --run <名> [--label <中文说明>]
    [--partition tools/research/seat_state.tsv] [--trace-out <图轨迹.json>] [--violations-out <违例.json>]
    [--report <报告.md>] [--expect <种类>[,<种类>]] [--dir <轨迹所在目录>]
```

**优先图**（多版本冲突图）：节点 = 行为执行；每个键的版本由写的 `base` 连成树（权威上是按位置的链）。边：
- 写后读 wr：版本的写者 → 读到它的行为；
- 读后写 rw：读者 → 所读版本之后的写者（读的是对方写之前的版本）；
- 写后写 ww：被覆盖版本的写者 → 覆盖者。两个可交换算子（sum/union/max/once）的写互不排序（D070-2）；行为对自己以可交换算子写的键的读是增量的一部分，不计。
- 个人键按属主分开（两席各自的钱包不是同一个键）；显示数据（`layer = display`）不进图（D073）。

**四类违例**（D076）：

| 种类 | 判据 |
| --- | --- |
| `cycle` | 优先图有环（Tarjan 强连通分量 > 1），给出一条环和每条边的依据 |
| `out_of_bounds_write` | 读写了只在别的图可达的键（`reach = map:X`，行为在别段）；写了别席的个人键；声明 1 类却写世界键；声明 2 类却写互斥/未分类键；可交换键的不可交换写法（sum 写成非数值、max 变小或清除、union 删成员、once 改写）；非权威进程本地写互斥世界键且未校验读版本 |
| `missing_barrier` | 效果键（`kind = effect`）被一席写并在位置 P 提交，另一席在其后（提交位置 > P）读它却读到写之前的版本，且提交时没校验读版本（D071 补充） |
| `uncommitted_visible` | 读带 `uncommitted`（读到已串流但未收到提交标记的版本，D074）；或读了显示数据又写了正确性状态（显示数据进入判定，D073） |

**输出**：报告（Markdown：各进程行为/读/写/截断、违例计数、读集不完整的行为、每条违例的轨迹步骤）；图轨迹（graphview 格式，每个“运行/行为@席”一个节点，读写集为运行时实测，跨席读到别席写下的效果键生成真实的写后读依赖 fence，换房生成同步点）；违例文件（`--violations` 格式，节点与边都在图里；越界读写的那条边由 `sync_graph.py` 作为违例本身接受）。两份都先用 `sync_graph.build` 校验再写出。退出码：找到的违例种类恰为 `--expect` 时 0。

```
python tools/research/sync_graph.py --partition tools/research/seat_state.tsv \
    --trace tools/research/seat_trace.json --trace <各运行的图轨迹.json> ... \
    --violations <各运行的违例.json> ... --site <展示页目录>
```

## 4. 测试

- `tests/test_serialcheck.py`（python/unittest）：串行申请无违例、个人键按席、可交换增量互不排序、两访客同一版本上的丢失更新成环、写偏斜成环、越界写各条判据、效果键漏屏障（以及读到写之后/已校验时不报、生成 fence）、未提交可见与显示数据进入判定、`ver:` 经 publish 解析、未知引用报错、命令行 `--expect` 与导出。
- `tests/serialtrace_stock.lua`（all.py `lua/serialtrace_stock`，需安装的原版脚本）：在原版 `Main.lua` 调度器 + 真实 `hack/game.lua`（席位上下文开）上：同步作用域是一个行为（席、键级写、个人读的属主）、跨 `wait` 的线程行为（地块参数、穿插写者成为 base）、敌人效果键的跨席写后读、`pairs` 的整表读、行为内起的线程属于该行为、未追踪代码改过的值为 `ext` 版本、代理与 `next` 从不留在片段外、`Personal.attach` 未被代理误判；随后检查器在两份转储上：穿插的收获是真实的丢失更新（`--expect cycle`），关掉个人分区切换后为越界写（`--expect out_of_bounds_write`）。

## 5. 实机（`tools/trio/live-serialcheck.ps1`）

见第 6 节的读回。每项：CLI 前态 → `serialtrace on` → 跳转本身的动作 → `serialtrace dump` → 读回 + 检查器。S1 p2 两席领不同神；S2 bossmp L2 波吕斐摩斯抓取（`live-bossmp.ps1 -Only L2 -SerialTrace`）；S3 故意违例（关掉个人分区切换）。hub H5（花园并发申请）在 hub 合入后补。

## 6. 实机读回（2026-12-02，第 6 轮，`9c4cc98`，`tools/trio/live-serialcheck.ps1 -Publish`，视频 key `serialcheck/S1|S2|S3`）

| 项 | 前态（CLI） | 动作 | 后态读回 | 检查器 |
| --- | --- | --- | --- | --- |
| S1 p2 两席领不同神 | seatctx on、god lock、`loot ApolloUpgrade` + `enter F_Combat02`、`met`、`env clear`；轨迹 on | 席 1 领阿波罗；（暂停记录：`loot ZeusUpgrade` + `enter F_Combat03`、`met`、`env clear`、检查点 `sczeus`；恢复）席 2 领宙斯、席 1 领另一个宙斯 | 席 1 `ApolloSpecialBoon,ZeusManaBoltBoon`，席 2 `ZeusWeaponBoon`（无阿波罗）；席位上下文 leak/foreignWrite/caught/error/openAtRefresh 全 0；两访客木偶 25、viewGuard +0 | 8 个行为（3 次授予 + 出口解锁任务 + 换房同步点 `RoomEnd:F_Combat02`），违例 0；读集不完整 3/8（`UnlockRoomExits` 遍历顶层与超片段上限，`Personal.saveWith` 参数） |
| S2 bossmp L2 抓取 | `live-bossmp.ps1 -Only L2`：bossN 检查点、席 1 远离/席 2 贴近、`aggro force Polyphemus 2`；轨迹随录像开 | `boss weapon PolyphemusPlayerGrab`（他自己的 AI 出招） | 只有席 2 被封（`PolyphemusPlayerGrab+PreGrab`），席 1 移动 288；释放、被甩开、再移动 288；两访客 rule 9 通过 | 422 个行为（伤害作用域、AI 与触发任务），违例 0；最大片段 27 ms，总开销 1.1 s；读集不完整 372/422（伤害事件参数表被改写：`args`；其他单位：`unit`）——这部分不能断言无冲突 |
| S3 故意违例 | `reset sczeus`、god lock；轨迹 on、`fault personal on` | 席 2 领宙斯 | — | `--expect out_of_bounds_write` 通过：席 2 的授予写了席 1 的个人键 `GameState.LastPickedTraitName`（`ApolloSpecialBoon → ZeusSpecialBoon`） |

前几轮发现并在根源修掉的记录器问题（都由实机暴露，离线 `tests/serialtrace_stock.lua` 各加了复现）：
1. 第 1 轮 L2 记到 0 个行为：抓取是引擎触发的任务，不经 `SeatContext.scoped` → 加“任务行为”（`resume` 处）。
2. 第 2 轮服务器停住：`pause` 期间片段跨 `wait` 未关闭，下一片段断言 → 片段在 `wait` 总是关闭；记录器从不在游戏里报错（`stale` 计数）。
3. 第 3 轮席 2 绑定被退役（`seat2 unbound`）：代理对象与真表不相等，H2T 在片段里取到的 `g.CurrentRun` 代理后来与真表比较失败 → 改为原地挖空，身份不变。
4. 第 4 轮服务器停住：`off` 在片段已关后再卸一次，把全局 `next` 置空 → 只还原一次（替身环境里 `next` 也设成原始全局，与游戏一致）。
5. 第 5 轮 `reset` 不能就绪：`off` 之后起的线程又开了片段，无人关闭 → 只在钩子装着时开片段；`RoomHistory` 前像 2.5 s → 列表只记长度与元素身份。

展示页：`python tools/research/serialcheck_page.py --site <展示页目录>` 从提交的实机轨迹（`tools/research/serialcheck_runs/<运行>/serialtrace-authority.json`）重跑检查器（带期望）并与 perseat 的 `seat_trace.json` 一起导出 `graph.json`；`tests/test_serialcheck.py` 的 `LiveRunsTest` 每次全量都重跑并校验页面。hub 与访客端见第 7 节。

## 7. 第二段：hub 与访客端（2026-12-02，`69dfce6`，`tools/trio/live-serialcheck-hub.ps1 -Publish`，视频 key `serialcheck/hub-h5|hub-h35|hub-fcommit|hub-fclaims`；同一把锁内也重跑了第 6 节三项，key `serialcheck/S1|S2|S3`）

服务器与两个访客都开轨迹（`TraceStart` 在各节前态之后），转储三份，检查器合起来查。

| 项 | 前态（CLI） | 动作 | 后态读回 | 检查器 |
| --- | --- | --- | --- | --- |
| h5 世界申请 | `reset new Hub_Main` + 成熟地块 558335，两访客本地、各两次检验 | H5a 席 1 收获；H5b 地块重新成熟后两席几乎同时收获；H5c 席 1 种植空地块 | live-hub 原有读回全部通过（权威服务席 1、收获只进席 1 钱包、两访客地块已收获；并发时一批准一拒绝、收获总数 1；种植后两访客地块已种） | 33 个行为（权威的申请判定 `HubClaim.judge`、收获/种植任务按原版名 `UseGardenPlot`/`GardenPlantSeed`、上行归约；访客的本地使用任务与上行批次），违例 0 |
| h35 汇合同步点 | 席 1 在 Hub_PreRun、席 2 在 Hub_Main，各自本地给世界库存 MixerShadow 加 2、加 3（相对各自当前值） | 席 1 本地走进 Hub_Main | 权威 MixerShadow 0+2+3=5，两访客读回 5，保持解除，互相可见，下一次检验世界一致 | 22 个行为，汇合同步点 `HubMerge#<id>`；违例 1 条越界：访客 1 在 Hub_PreRun 载图时原版读了整张 `GameState.GardenPlots`（`PatchLogic.lua:52`），分区表把它标成仅 Hub_Main 可达——真实的数据问题，lead 已转 hub 把 reach 改 global，改后这条期望转为 0 |
| fcommit 故意违例 | 同上前态；访客 1 `serialtrace guest 1 fault commit on` | 权威 `state set` 地块未成熟 → 访客 1 未等提交标记就装入串流版本 → 访客 1 本地用地块 | 访客 1 读回未成熟（在任何提交之前） | `uncommitted_visible`：访客 1 的 `UseGardenPlot` 读 `GardenPlots.558335` 来自未提交版本（`--expect uncommitted_visible` 通过） |
| fclaims 故意违例 | 同上前态；两访客 `fault claims on` | 两访客同时本地用同一成熟地块 | 两访客本地都收获了（地块空、各自钱包 +1），权威地块未变 | `cycle`（两席 `UseGardenPlot` 从同一版本读、各自写：丢失更新）+ 两条 `out_of_bounds_write`（访客本地写互斥地块、无申请无校验）（`--expect cycle,out_of_bounds_write` 通过） |

同一轮重跑的第 6 节：S1 p2 违例 0；S3 故意违例 `out_of_bounds_write`；S2 L2 违例 0（读集不完整 53/91，伤害事件参数已不再计入，余下为其他单位 `unit` 与长任务 `long`）；L2 的“席 2 再次移动”探针在轨迹开着时 4 次里 3 次被传到墙边（`near Polyphemus` 取决于 boss 当时的位置，轨迹开销改变了它的时序；不开轨迹的对照通过），改为传到席 1 旁后复跑（`1aaf6b0`）：全部通过，dx=239，违例 0。

**这一段由轨迹查出并修掉的问题**（每条都有离线复现）：
1. `Ctx.retask`（`src/hack/seat_context.lua`）直接赋 `run.Hero`，没走统一切换点 `setHero`：敌人 AI 改目标后同一片段里英雄已是新目标、`GameState` 里仍是旧目标的个人分区与每席世界字段，它起的线程（`PlayVoiceLines`、`HandleSpawnerBurst`）把席 1 的语音记录写进了席 2 的个人分区（修复前的 L2 轨迹 `serialcheck_runs/L2-before-retask`：5 条越界写）。改为 `setHero`，注明它是唯一切换点（剩下两处裸赋值是外来写入后的复位，世界里本来就是那位英雄的字段，已注释）。回归：`tests/serialtrace_stock.lua` 两例（子任务的个人写落在新目标的分区；同一场景的轨迹无越界），旧代码失败。
2. 行为身份：hub 合入后 `ThreadInSeatContext` 把原版函数包成闭包，行为名变成 `world_purchase.lua:101`（flaky 报告的 `serialtrace_stock` 两例失败）。改为包装处显式声明（`hack/task_alias.lua`），记录器只查表。
3. live-hub h35 前态：席 1 的 +2 可能已归约并流到访客 2，访客 2 再写绝对值 3 只算 +1（第 3 轮 0+2+3=3）→ 改为相对各自当前值加；回 Hub_Main 前等访客 1 的 Hub_PreRun 门就绪。
4. 记录器自身：访客载图时成千个 `OnSpawn` 空任务（静默）、地块带 `ObjectId` 被当成单位（参数先查分区）、上行归约与批次写是同一版本线（检查器）、未上行的本地写在装入后保留写者、`dump` 只拷本运行的访客轨迹。

## 8. 交接（2026-12-02，额度收尾）

**已完成并验证**（第一、二段均已由 lead 审核合入 h2t-development；之后的提交 `28a5fb2` 待合）：
- 记录器 `tools/testpkg/serialtrace.lua`（权威 + 访客，`trio serialtrace [guest <席>] on|pause|resume|status|dump|off|fault ...`）、检查器 `tools/research/serialcheck.py`、页面数据 `tools/research/serialcheck_page.py`（读 `tools/research/serialcheck_runs/` 里提交的实机轨迹，带期望重跑）。
- 实机脚本：`tools/trio/live-serialcheck.ps1`（S1 p2、S2 bossmp L2、S3 故意违例）、`tools/trio/live-serialcheck-hub.ps1`（hub h5、h35、fcommit、fclaims；点源 `tools/milestone/live-hub.ps1 -SerialTrace`）。最后一轮全部通过（§6–§7），视频已发布。
- 由轨迹查出并修掉：`Ctx.retask` 绕过 `setHero`（§7）；行为身份改为显式声明 `hack/task_alias.lua`。
- `28a5fb2`：story 合入后的包装登记——钩子链每一环声明它最终运行的原版函数（闪回把钩子的 `nextFn` 交给 `InSeatContext`，原来名为 `hooks.lua:81`），任务日志的完成条件闭包声明 `IsGameStateEligible`；`credits.lua` 不交任何函数给 thread/作用域，`hub_claim` 的 quest 种类同步执行；回归在 `tests/serialtrace_stock.lua`（去掉声明即失败）。全量见 done 报告。

**做了一半 / 等待中**：
- h35 的 GardenPlots 越界：等 hub 把分区表里 `GardenPlots` 的 reach 改为 global（lead 已转）。改后：把 `tools/trio/live-serialcheck-hub.ps1` 的 `$expect.h35` 与 `tools/research/serialcheck_page.py` 里 `hub-h35` 的期望改为空；重跑 `.\tools\h2t.ps1 trio run --owner serialcheck --expect 25m --wait 1800 --cmd "& .\tools\trio\live-serialcheck-hub.ps1 -Out <dir> -Only h35 -Publish"`；把 `<dir>\traces\h35\serialtrace-*.json` 拷进 `tools/research/serialcheck_runs/hub-h35/`；`python tools/research/serialcheck_page.py --site <h2t-videos 目录>`；`python -m unittest tests.test_serialcheck`（LiveRunsTest 的违例种类集合仍含 out_of_bounds_write：来自 fault、fclaims、L2-before-retask）。

**已知问题**：
- 读集盲区（§1.1）：其他单位 `ActiveEffects` 以外字段（`unit`）、长任务超片段上限（`long`）、被改写的非分区参数表（`args`，如 `PlayVoiceLines` 的台词表）。L2 仍有 53/91 个行为读集不完整——这部分“无违例”不能当作无冲突。
- 记录器有开销（L2 约 1–2 s / 项，最大片段约 50 ms），会改变时序；依赖 boss 站位的探针要用确定的前态（L2 已改为传到席 1 旁）。
- 访客本地任务很多：静默与上限之外可能截断（报告列 `truncated`、`emptyActions`）。
- 新的 H2T 包装若把原版函数交给 thread/席位作用域，必须 `TaskAlias.wrap` 登记，否则行为以 `文件:行` 命名、按名字找行为的测试会失败。

**怎么跑**：
- 离线：`python -m unittest tests.test_serialcheck tests.test_sync_graph`；`luatex --luaonly tests/serialtrace_stock.lua "<Hades II>/Content/Scripts" <tmp>`（或 `python tests/all.py --tier all --lua <luatex> -k serialtrace`）。
- 实机：`.\tools\h2t.ps1 trio run --owner serialcheck --expect 25m --wait 1800 --cmd "& .\tools\trio\live-serialcheck.ps1 -Out <dir> -Publish"`；hub 同上换 `live-serialcheck-hub.ps1`。
- 页面：`python tools/research/serialcheck_page.py --site <展示页目录>`；`node tools/research/sync_graph/check_page.mjs <展示页目录>`。
