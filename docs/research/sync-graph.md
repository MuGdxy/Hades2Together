# 同步计算图：数据格式、导出与展示页（D070/D071）

D070：每个玩家行为是计算图上的一个节点，读集 R / 写集 W 落在状态分区的“表+键”上，按写集分类。D071：正确性标准是可串行化——多人并行执行的结果等于所有行为在权威上按某个串行顺序执行的结果。本文定义 `graph.json` 的格式、导出工具 `tools/research/sync_graph.py` 的输入，以及展示页 `graph.html`。

## 1. 分类规则（导出工具计算并校验）

| 写集 | 分类 | 执行方式 | 为何可串行化（D071） |
| --- | --- | --- | --- |
| 全部落在本席个人（或派生）分区 | 1 | 本地立即执行 | 没有第二个写者，与任何行为可交换 |
| 含世界键，且其合并算子都可交换（sum/union/max/once），无 exclusive | 2 | 本地执行，增量上报，权威按合并算子归约 | 合并满足交换律、结合律，任意交错的归约结果相同 |
| 含 exclusive 世界键（或分区表里没有的键） | 3 | 乐观执行 + 提交时校验读版本，或先取租约 | 被接受的提交按版本号/租约全序排列 |

- 读集不影响分类，但读互斥键会与他席的写构成读-写冲突（见 §2.3 冲突边）。
- 分区表里查不到的键记为 `unknown`，按最保守的 exclusive 世界键处理（页面标红，需 perseat 补分区）。
- 同步点（屏障）不改变分类：屏障里的行为由权威串行执行，屏障前后的行为按屏障排序。

## 2. graph.json

```json
{"version": 1,
 "meta": {"title", "generated", "sample": true|false,
          "sources": [{"source", "sample", "actions", "barriers"}],
          "counts": {"action", "state", "sync", "edges"}},
 "nodes": [...], "edges": [...]}
```

### 2.1 节点

公共字段：`id`、`kind: action|state|sync`、`label`（中文）、`desc`（中文）、`source`（来自哪份输入）、`sample`（是否样例）。

| kind | id | 额外字段 |
| --- | --- | --- |
| action | `action:<name>` | `name`、`class: 1|2|3`、`class_reason`（由写集生成的分类理由）、`why`（输入给的补充理由）、`serial`（D071 可串行化理由，必填；缺省时为“待补…”且 `serial_pending: true`）、`area: hub|run|combat|…`、`group`（hub-two-maps 的 A–E 类等）、`where`（原版出处 文件:行）、`self_conflict`（可选：两个席同时做此行为会写-写冲突的互斥状态 id 列表） |
| state | `state:<table>.<key>` | `table`（全路径，如 `GameState.GiftRecord`）、`key`（`*` = 整表 / 表级默认）、`partition: personal|world|derived|unknown`、`merge: sum|union|max|once|exclusive`（仅 world，其余为 null）、`where`、`of`、`areas`（读写它的行为所在区域） |
| sync | `sync:<name>` | `name`、`where`（依据的决定号或出处） |

state 节点粒度是“表+键”；键过多时按表聚合（`key = "*"`），在 `desc` 里说明。

### 2.2 边

公共字段：`id`、`kind`、`from`、`to`、`desc`（中文：读/写了什么、为何影响分类）、`merge`（目标/来源状态的合并算子，非世界为 null）、`sample`。

| kind | from → to | 说明 |
| --- | --- | --- |
| read | state → action | 行为读了这个键 |
| write | action → state | 行为写了这个键；`merge` 与状态一致 |
| barrier | sync → action | 行为在该同步点内由权威执行（或在此被归约） |
| conflict | action → action | 两个行为在同一互斥（或未分类）世界键上，至少一方写：`types`（`写-写`/`读-写`）、`states`（冲突的状态 id）。由导出工具生成，不从输入读 |

## 3. 输入

### 3.1 分区表（perseat：`tools/research/seat_state.tsv`）

TSV，表头：`table, key, part, merge, of, where, why`。

- `table` 全路径（`GameState.TextLinesRecord`、`CurrentRun.UseRecord`；顶层标量用 `table=GameState, key=PrimaryWeaponName`）。
- `key = *` 是该表的默认，具体键的行覆盖它。
- `part = personal|world|derived`；`world` 必须填 `merge`，其他必须留空。

### 3.2 追踪结果（perseat 的 R/W 追踪器、hub 的 A–E 交互）

```json
{"source": "<谁、哪个提交>", "sample": false,
 "actions": [{"name": "UseNPC.private", "label": "NPC 私聊", "desc": "…", "area": "hub", "group": "A",
              "where": "InteractLogic.lua:61", "class": 1, "why": "…", "serial": "…",
              "reads":  [{"table": "GameState.TextLinesRecord", "key": "*", "note": "…"}],
              "writes": [{"table": "GameState.TextLinesRecord", "key": "*", "part": "personal", "note": "…"}]}],
 "barriers": [{"name": "Depart", "label": "出发", "desc": "…", "where": "D068-3", "actions": ["EscapeDoor"]}]}
```

- 每项的 `part`/`merge` 可省，省略时按分区表（先查 `table+key`，再查 `table+*`）补；查不到为 `unknown`。
- `class` 可省；给了就必须与写集算出的一致，否则导出失败。
- `serial` 每个 action 都应给（D071）。
- 多份追踪结果可以一起传，`name` 不能重复。

## 4. 导出与刷新展示页

```
# 样例图（追踪器合入前；读写键人工标注，全部 sample=true）
python tools/research/sync_graph.py --site <展示页目录>

# 真实数据
python tools/research/sync_graph.py --partition tools/research/seat_state.tsv \
    --trace <perseat 追踪结果.json> --trace <hub A–E 结果.json> --site <展示页目录>

# 自检（不需要浏览器）
python tools/research/sync_graph.py --check <展示页目录>/graph.json
node tools/research/sync_graph/check_page.mjs <展示页目录>
```

`--site` 写 `<目录>/graph.json` 并把 `tools/research/sync_graph/graph.html` 拷过去；`--out <文件>` 只写 JSON。当前展示页目录：`agent-server/data/tmp/Es3xLA5-iG7B/site/h2t-videos/`（页面地址 `/site/Es3xLA5-iG7B/jnocuSjdodw8im0Rv7xpLD/h2t-videos/graph.html`）。

样例输入在 `tools/research/sync_graph/`：`sample_partition.tsv`、`sample_trace.json`（据 `hub-two-maps.md` A–E 与 `hub-local.md` §1.2，原版出处为本机 Steam v1.143476 `Content/Scripts`），未经追踪器验证，样例里的分区与合并算子是待 perseat 定的建议。

## 5. 展示页

- 三列分层布局：同步点 | 行为（按分类排序）| 状态（按分区：个人、派生、世界·可交换、世界·互斥、未分类）。手写 SVG，无外部依赖，浅色/深色跟随系统。
- 颜色与形状：行为为圆角框，按 1/2/3 类着色；状态：个人为圆、世界为菱形（可交换蓝、互斥橙）、未分类为红方块；同步点为六边形。边：读虚线、写实线（颜色同目标状态）、屏障点线、冲突红色弧线。
- 过滤：区域、分类、分区、边种类；搜索（行为名、表、键、出处、说明）；“突出冲突”只突出冲突边与两端。
- 点击节点或边，右侧面板显示：描述、原版出处、分类理由、可串行化理由（D071）、读集/写集（含合并算子与每条边的说明）、所属同步点、冲突。面板里的链接可跳到相关节点/边；地址栏 `#<id>` 可直接分享选中项。

## 6. 测试

- `tests/test_sync_graph.py`（随 `python tests/all.py` 的 python/unittest）：分类规则、声明分类不符被拒、边两端存在且种类正确、屏障指向不存在的行为被拒、冲突边（写-写、读-写，可交换键不产生）、缺 serial 标记、校验器发现篡改、分区表 world 缺 merge 被拒、样例 CLI 导出 + `--check`。
- `check_page.mjs`：graph.json 一致性、页面脚本可编译、无外部 URL、脚本用到的元素 id 都存在。
