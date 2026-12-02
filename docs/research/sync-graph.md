# 同步计算图：数据格式、导出与展示页（D070–D076）

D070：每个玩家行为是计算图上的一个节点，读集 R / 写集 W 落在状态分区的“表+键”上，按写集分类。D071：正确性标准是可串行化——多人并行执行的结果等于所有行为在权威上按某个串行顺序执行的结果；一个行为写下、其后行为读取并受影响的状态是写后读依赖（fence）。D072：计算图按图（房间/地图）分段，段间是同步点（战斗房结束、跨图汇合、主线 NPC）。D073：只有可达集合相交才需要同步；每个状态键标可达范围，显示数据（可见性）另成图层，不进正确性判定。本文定义 `graph.json` 的格式、导出工具 `tools/research/sync_graph.py` 的输入，以及展示页 `graph.html`。

## 1. 分类规则（导出工具计算并校验）

| 写集 | 分类 | 执行方式 | 为何可串行化（D071） |
| --- | --- | --- | --- |
| 全部落在本席个人（或派生）分区 | 1 | 本地立即执行 | 没有第二个写者，与任何行为可交换 |
| 含世界键，且其合并算子都可交换（sum/union/max/once），无 exclusive | 2 | 本地执行，增量上报，权威按合并算子归约 | 合并满足交换律、结合律，任意交错的归约结果相同 |
| 含 exclusive 世界键（或分区表里没有的键） | 3 | 乐观执行 + 提交时校验读版本，或先取租约 | 被接受的提交按版本号/租约全序排列 |

- 读集不影响分类，但读互斥键会与他席的写构成读-写冲突（见 §2.2 冲突边）。
- 显示数据图层（`layer = display`）的读写不参与分类与冲突。
- 分区表里查不到的键记为 `unknown`，按最保守的 exclusive 世界键处理（页面标红，需 perseat 补分区）。
- 同步点（屏障）不改变分类：屏障里的行为由权威串行执行，屏障前后的行为按屏障排序。

## 2. graph.json

```json
{"version": 2,
 "meta": {"title", "generated", "sample": true|false,
          "sources": [{"source", "sample", "actions", "barriers", "fences"}],
          "partition": {"path", "rows", "sample"},
          "segments": [{"id", "label", "desc", "source", "sample", "actions"}],
          "counts": {"action", "state", "sync", "edges", "violations"}},
 "nodes": [...], "edges": [...], "violations": [...]}
```

### 2.1 节点

公共字段：`id`、`kind: action|state|sync`、`label`（中文）、`desc`（中文）、`source`（来自哪份输入）、`sample`（是否样例）。

| kind | id | 额外字段 |
| --- | --- | --- |
| action | `action:<name>` | `name`、`segment`（所在的图/房间，D072）、`class: 1|2|3`、`class_reason`（由写集生成的分类理由）、`why`（输入给的补充理由）、`serial`（D071 可串行化理由，必填；缺省时为“待补…”且 `serial_pending: true`）、`area: hub|run|combat|…`、`group`（hub-two-maps 的 A–E 类等）、`where`（原版出处 文件:行）、`self_conflict`（可选：两个席同时做此行为会写-写冲突的互斥状态 id 列表） |
| state | `state:<table>.<key>` | `table`（全路径，如 `GameState.GiftRecord`）、`key`（`*` = 整表 / 表级默认）、`partition: personal|world|derived|unknown`、`merge: sum|union|max|once|exclusive`（仅 world，其余为 null）、`reach: personal|map:<图>|global`（D073 可达范围）、`layer: ""|display`（display = 显示数据）、`state_kind: state|effect`（effect = 单位身上的效果状态）、`where`、`of` |
| sync | `sync:<name>` | `name`、`where`（依据的决定号或出处）、`segments`（两个 = 它隔开的前后段，如跨图汇合 `[Hub_Main, Hub_PreRun]`；一个 = 段内同步点，如主线 NPC、战斗房结束） |

state 节点粒度是“表+键”；键过多时按表聚合（`key = "*"`），在 `desc` 里说明。

### 2.2 边

公共字段：`id`、`kind`、`from`、`to`、`desc`（中文：读/写了什么、为何影响分类）、`merge`（目标/来源状态的合并算子，非世界为 null）、`sample`。

| kind | from → to | 说明 |
| --- | --- | --- |
| read | state → action | 行为读了这个键 |
| write | action → state | 行为写了这个键；`merge` 与状态一致 |
| barrier | sync → action | 行为在该同步点内由权威执行（或在此被归约） |
| conflict | action → action | 两个行为能到达同一互斥（或未分类）世界键，至少一方写：`types`（`写-写`/`读-写`）、`states`（冲突的状态 id）。由导出工具生成，不从输入读 |
| fence | action → action | 写后读依赖：`table`、`key`；来自输入的 `fences` |

读写边另有 `layer`（与状态一致）。校验：`reach = map:X` 的状态只能被 `segment = X` 的行为读写（D073）。

### 2.3 违例（D076，serialcheck 运行时检查）

`violations[]`：`{id, kind, nodes, edges, desc, trace, source, sample}`。

- `kind`：`cycle`（冲突图成环，不可串行化）、`out_of_bounds_write`（越界写：写了 R/W 集或可达范围之外的键）、`missing_barrier`（漏屏障）、`uncommitted_visible`（未提交可见）、`other`。
- `nodes`：图里的节点 id（输入里可以只写 action 名，导出时补成 `action:<名>`）；`edges`：图里的边 id。都必须存在，否则导出失败。
- `trace`：执行轨迹，数组；每步是对象（页面按列显示，常用列 `seq, tick, seat, action, op, table, key, version, value, note`，`action` 会链接到行为节点）或字符串。

## 3. 输入

### 3.1 分区表（perseat：`tools/research/seat_state.tsv`）

TSV，表头：`table, key, part, merge, of, where, why`，可选 `reach, layer, kind`。

- `table` 全路径（`GameState.TextLinesRecord`、`CurrentRun.UseRecord`）；顶层标量写 `GameState.PrimaryWeaponName` / `*`（`GameState` / `PrimaryWeaponName` 也接受，导出时统一成前者）。
- `key = *` 是该表的默认，具体键的行覆盖它。查找顺序：`表+键` → `表+*` → 父表 `+*` → 再上一级……（所以 `CurrentRun *` 是所有未列出的 CurrentRun 键的默认）。
- `reach` 缺省：personal/derived → `personal`，world → `global`。
- 显示数据：`layer = display`；perseat 的写法 `part = display` / `reach = display` 也接受，导出为 `partition = personal, reach = personal, layer = display`（只有该席自己写自己的显示数据）。
- `part = personal|world|derived`；`world` 必须填 `merge`，其他必须留空。

### 3.2 追踪结果（perseat 的 R/W 追踪器、hub 的 A–E 交互）

```json
{"source": "<谁、哪个提交>", "sample": false,
 "segments": [{"name": "Hub_Main", "label": "十字路口主图", "desc": "…"}],
 "actions": [{"name": "UseNPC.private", "label": "NPC 私聊", "desc": "…", "area": "hub", "group": "A", "segment": "Hub_Main",
              "where": "InteractLogic.lua:61", "class": 1, "why": "…", "serial": "…",
              "reads":  [{"table": "GameState.TextLinesRecord", "key": "*", "note": "…"}],
              "writes": [{"table": "GameState.TextLinesRecord", "key": "*", "part": "personal", "note": "…"}]}],
 "barriers": [{"name": "Depart", "label": "出发", "desc": "…", "where": "D068-3",
               "segments": ["Hub_PreRun", "Run.FirstRoom"], "actions": ["EscapeDoor"]}],
 "fences": [{"from": "Demo.ApplyVulnerable", "to": "Demo.ReadVulnerable", "table": "Unit.Brawler.ActiveEffects", "key": "Vulnerable", "note": "可省"}],
 "violations": [{"kind": "cycle", "nodes": ["Garden.plant", "Garden.harvest"], "edges": ["conflict:Garden.harvest:Garden.plant"],
                 "desc": "…", "trace": [{"seq": 1, "seat": 1, "action": "Garden.plant", "op": "read", "key": "…", "version": 7}]}]}
```

serialcheck（`tools/research/serialcheck.py`，`docs/research/serialcheck.md`）由运行时轨迹产出一份追踪结果（每个“运行/行为@席”一个 action，读写集为实测，跨席效果键的写后读为 fence，换房为同步点）和一份违例文件；越界读写违例所指的那条边不触发 §2.2 的“图内可达”校验（它就是被报告的违例）。serialcheck 也可以单独给违例文件 `{"source", "sample", "violations": [...]}`，用 `--violations <文件>` 传入（可多个）。

- 每项的 `part`/`merge`/`reach`/`layer`/`kind` 可省，省略时按分区表补；查不到为 `unknown`。
- `class` 可省；给了就必须与写集算出的一致，否则导出失败。
- `serial` 每个 action 都应给（D071）。
- 多份追踪结果可以一起传，`name` 不能重复；同名段的标签取最先给出的。
- 段的顺序：同步点 `segments = [A, B]` 让 B 紧跟 A，其余按输入顺序。

## 4. 导出与刷新展示页

```
# 样例图（追踪器合入前；读写键人工标注，全部 sample=true）
python tools/research/sync_graph.py --site <展示页目录>

# 真实数据（perseat 分区表与追踪结果；hub 的 A–E 结果出来后再加一个 --trace，
# 不再需要的样例 trace 去掉即可）
python tools/research/sync_graph.py --partition tools/research/seat_state.tsv \
    --trace tools/research/seat_trace.json --trace <hub A–E 结果.json>     [--violations <serialcheck 违例.json>] --site <展示页目录>

# 自检（不需要浏览器）
python tools/research/sync_graph.py --check <展示页目录>/graph.json
node tools/research/sync_graph/check_page.mjs <展示页目录>
```

`--site` 写 `<目录>/graph.json` 并把 `tools/research/sync_graph/graph.html` 拷过去；`--out <文件>` 只写 JSON。当前展示页目录：`agent-server/data/tmp/Es3xLA5-iG7B/site/h2t-videos/`（页面地址 `/site/Es3xLA5-iG7B/jnocuSjdodw8im0Rv7xpLD/h2t-videos/graph.html`）。

当前展示页（2026-12-02，serialcheck）由 `tools/research/serialcheck_page.py` 生成：perseat 的 `seat_state.tsv` + `seat_trace.json`，加 serialcheck 三次实机运行时轨迹（p2 两席领不同神、bossmp L2 抓取、故意违例；`docs/research/serialcheck.md` §6）与它们的违例（真实的一条越界写），不再含样例。hub 的 A–E 真实追踪合入后再加。

样例输入在 `tools/research/sync_graph/`：`sample_partition.tsv`、`sample_trace.json`（据 `hub-two-maps.md` A–E 与 `hub-local.md` §1.2，原版出处为本机 Steam v1.143476 `Content/Scripts`），未经追踪器验证，样例里的分区与合并算子是待 perseat 定的建议。

## 5. 展示页

- 三列分层布局：同步点 | 行为（按段分框，段内按分类排序）| 状态（按分区：个人、派生、世界·可交换、世界·互斥、未分类、显示数据）。隔开两段的同步点画在两段之间，带一条虚线边界。手写 SVG，无外部依赖，浅色/深色跟随系统。
- 颜色与形状：行为为圆角框，按 1/2/3 类着色；状态：个人为圆、世界为菱形（可交换蓝、互斥橙）、未分类为红方块；同步点为六边形。边：读虚线、写实线（颜色同目标状态）、屏障点线、冲突红色虚弧线、写后读依赖粉色实弧线。只能在某张图到达的状态在标签后标“仅 <图>”。
- 违例（D076）：工具栏“违例（N）”按钮高亮全部违例节点与边（红色描边）；总览列出违例；点违例看说明、涉及的节点/边和执行轨迹表；涉及违例的节点/边面板里也列出违例。
- 过滤：段、分类、分区、边种类；“显示数据图层”开关（默认关）；搜索（行为名、表、键、出处、说明）；“突出冲突”只突出冲突边、写后读依赖边与两端。
- 点击节点、边或段标题，右侧面板显示：描述、原版出处、所在段、分类理由、可串行化理由（D071）、读集/写集（含合并算子、可达范围与每条边的说明）、所属同步点、冲突、写后读依赖；段面板列出边界同步点与段内行为。面板里的链接可跳到相关节点/边；地址栏 `#<id>` 可直接分享选中项。

## 6. 测试

- `tests/test_sync_graph.py`（随 `python tests/all.py` 的 python/unittest）：分类规则、声明分类不符被拒、边两端存在且种类正确、屏障指向不存在的行为被拒、冲突边（写-写、读-写，可交换键不产生）、缺 serial 标记、校验器发现篡改、分区表 world 缺 merge 被拒、父表回退与标量两种写法、显示数据不影响分类与冲突（含 perseat 的 display 写法）、图内可达键被别段行为读写被拒、段按同步点链排序、fence 边、违例（种类、节点/边存在、desc 必填）、样例 CLI 导出 + `--check`。
- `check_page.mjs`：graph.json 一致性（含显示层排除、图内可达、违例引用）、页面脚本可编译、无外部 URL、脚本用到的元素 id 都存在。
