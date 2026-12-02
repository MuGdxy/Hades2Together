# 每席资源与个人进度（perseat 第一段）

依据：D057-2、D058（1 剧情钥匙进世界库存、3 掉落每席一份、4 个人进度存房主世界、5 工具解锁世界装备个人、6 誓言全队）、D062、D064、D066 补充、D068-1、D069–D074、lead 2026-12-02（本地状态镜像只做一套）。研究底稿：[per-seat-resources](research/per-seat-resources.md)。原版出处为本机 Steam `Content/Scripts`。

## 1. 分区表（个人 / 世界 / 派生）

`src/gameplay/seat_state.lua`（纯数据，hub/dialog 共用同一份定义），生成的表 `tools/research/seat_state.tsv`（graphview 输入）。

- **GameState 全部 253 个顶层键**（原版代码 `GameState.X` 与数据需求路径 `{"GameState","X"}`，Debug/Test 文件除外）恰好各属一类：**个人 69、世界 161、派生 23**。`tools/research/seat_state.lua --check`（`tests/all.py` 的 `lua/seat_state_scan`）扫描原版脚本：有未分类键或分类表里有原版不再使用的键都失败；每行的出处（where）取扫描到的首个写入点（无写入取首个使用点），不手写。
- **个人**：钱包（`Resources`、`LifetimeResourcesGained/Spent`、`ResourcesViewed`、`UnviewedLastResourceGained`、`ResourcesInEscrow`、卡戎点、邮箱/经纪人兑换、商店钉选）；装备与解锁的“装备”部分（`PrimaryWeaponName`、`LastWeaponUpgradeName`、`WeaponsUnlocked` 的武器/形态、`LastAwardTrait`、`KeepsakeChambers`、`EquippedFamiliar`、使魔升级/服装、塔罗 `MetaUpgradeState` 与布局、`BadgeRank`）；送礼与好感（`GiftRecord`、`GiftTextLinesOrderRecord`、`GiftResourceRecord`、`GiftPresentation`，D064-1）；非主线对白记录（`TextLinesRecord`、`TextLinesChoiceRecord`、`SpeechRecord`、`NPCInteractions` 等，D068-1）；本席界面与教程状态。
- **世界**：咒语/装饰/点唱机、`FamiliarsUnlocked`（D058-5）、誓言（D058-6）、命运之书、花园地块、剧情标记与阶段、夜的历史与统计、终身战绩。每个世界键标**合并算子**（D070）：sum 58、union 23、max 7、once 24、exclusive 49；why 列写明可交换理由或为何互斥（D071）。
- **派生**：原版由其他键重算的缓存（夜历史缓存跟世界，塔罗花费缓存跟个人）。
- **分拆表**（同一张表里个人与世界条目并存，按“表+键”分类）：`Resources` 里的剧情钥匙 `HadesSpearPoints`、`MixerMythic`、`MixerShadow`（D058-1、D061-6）为世界库存；`WeaponsUnlocked` 里的工具 `Tool*` 为世界（D058-5）；`TextLinesRecord`/`TextLinesChoiceRecord`/`CurrentRun.HubTextLinesRecord` 里的主线句（dialog 的 `mainline_choices.dialogues`，经 `SeatState.setMainline`）为世界。
- **CurrentRun**：14 个随席记录（13 个随 GameState 同名记录，如 `TextLinesRecord`、`ResourcesGained/Spent`、`GiftRecord`，加 `NextHeroStartPoint`：Hub 内换图是个人行为）；15 个本夜计数记录标 sum/once（追踪器发现，`ConsumableRecord` 等原版写作 `(x or 0)+1`）；其余 CurrentRun 键默认世界 exclusive（权威运行的房间/遭遇/奖励）。英雄相关的 CurrentRun/MapState 字段是 P4 的随席字段（seat-context §11）。
- **可达性**（D073）：reach 列：个人键 personal；世界键 global，花园地块 `map:Hub_Main`（DeathLoopData.lua:4083 HubGardenPlot 在 Hub_Main）。显示数据（他席位置、朝向、动作、外观、名牌）单列 `Display.Seat`，`layer=display`，不进同步判定。

接口（`SeatState.*`）：`classify(tbl, key)`、`personalKeys(root)`、`extract(GameState, CurrentRun)`（个人分区深拷贝，去掉世界条目）、`worldOf`、`compose(world, personal)`（原版形状）、`encode`（键序无关规范串）、`digest`（两路 FNV-1a32，16 位十六进制）、D074 串流：`diff`/`apply`（表+键粒度增量）、`chunk`（按字节上限分片，`{v, base, i, n, ops}`）、`assemble`（缺片报缺号）、`commit`/`verify`（提交标记 = 版本 + 摘要，摘要不符不发布）。

## 2. 随席交换（权威端）

`src/hack/seat_personal.lua`，由 `seat_context.lua` 的 `setHero`（与 P4 字段交换同一个切换点）驱动：席位上下文把 `CurrentRun.Hero` 换成某席英雄时，GameState 的个人顶层键与 CurrentRun 的个人记录指向该席的表（标量直接换值）。所以原版代码在某席上下文里读写的就是该席的钱包与装备，原版函数不改。

- **按玩家身份存**（D058-4、D060-4）：每席状态以名册显示名为键（net 阶段换 Steam ID）；同一玩家换了座位仍取回自己的状态。持有世界的席换了玩家时，先把世界里的值存给原玩家。
- **模板**：首次接入时存档自身的个人值是模板（房主世界的“存档本人”）；新玩家从模板深拷贝开始（D058-7 中途加入复制随机玩家是第二段）。`seatctx off` 把模板放回 GameState，世界条目并回模板表；再 on 时各席状态仍在。
- **世界库存**：分拆表的每席表只存本席条目，元表把世界条目的读、写、`pairs` 转发到同一张世界表；任何席、任何上下文读 `GameState.Resources.HadesSpearPoints` 都是同一份，原版需求路径照常成立。已知边界：原版直接 `next(t)`（`IsEmpty`、`DeepCopyTable`）只看到本席条目。
- **一夜**：CurrentRun 的个人记录按（玩家，这一夜的 CurrentRun）存；新的一夜（原版 `StartNewRun` 换了 CurrentRun）各席从空表开始，钱包等 GameState 值保留。
- **唯一写入口**：`Game:SeatPersonalApply(seat, ops)` → `Personal.applyOps`（lead 2026-12-02：dialog 的本地私聊结果、hub 的个人增量都走它）。ops 为 `SeatState.diff` 的表+键操作；逐路径 classify，只写该席个人条目（写进该席的实时表，无论它此刻是否持有世界），世界路径（剧情钥匙、工具、主线句、任何非个人键）拒收并计数（`seatPersonal applied= applyRefused=`）；写完该席版本加一并重算摘要，返回 `{applied, refused, version, digest}`。
- **共享对白记录写入每席**：`Personal.writeEach(P, g, seats, root, key, entry, value)`（dialog ③：非主线共享对白写入每个在线席；离线席补写是第二段）。
- 读回：`wallet [seat] [资源 ...]`（发行包）：每席 `id owner digest walletDigest 资源=数量`、`inventory`、`seatPersonal keys attached owner players swaps created attach wrapped runReset inventory`；`seatctx status` 末尾也有 `seatPersonal` 行。测试包 `wallet set <席> <资源> <n>`（前态：写入该席钱包，剧情钥匙写入世界库存）。trio：`trio wallet ...`。

## 3. 掉落每席一份

原版资源掉落（`UseConsumableItem`，InteractLogic.lua:979 → `AddResources`）在领取席的上下文里运行，进该席钱包。每席各有一份掉落物由 p5use 的统一份额模型（`gameplay/shares.lua`、`hack/seat_use.lua` 的 pickup：每席一份、物件留到所有在线席领完）提供；本分支在 p5use 合入前只验证钱包一侧（离线：两席各在自己上下文跑原版 `UseConsumableItem`，各 +1；只一席领时另一席不变）。p5use 合入后 `live-perseat.ps1 -Drop` 跑 boss 掉落两席各 +1（lead 决定 (a)）。

## 4. 访客端呈现（规则 9）

`gameplay/seat_wallet.lua`：权威每步读各席钱包视图（本席条目 + 世界库存），按摘要变化分版本，经 snap2 的 `own.wal`（只发给该席连接，`{v, r}`，新版本或每 5 s 发全表）。访客 `client/wallet_hud.lua` 画一行“钱包：…”（本窗口语言，资源名用原版文本键），**只是显示**（D073 可见性层）：访客本地 GameState 的镜像只有一套，由 hub 的版本通道负责（lead 2026-12-02）。读回 `view-status.txt` 的 `walletHud seat v digest shown wallet text`，digest 与权威 `wallet` 的 `walletDigest` 相同。

## 5. 计算图（D070–D074）

- 追踪器 `tests/lib/rw_trace.lua`：在 stock world 上用代理表包住 GameState、CurrentRun 与单位表，跑一次原版函数，记录表+键粒度的读写集；每项带 part/merge/reach/kind（state|effect）；按写集分 1/2/3 类并给出可串行化理由（serial）；同一世界键既读又写的 2 类在理由里注明“读仅用于增量”的前提；按记录顺序给 fence（effect 键的写者 → 之后的读者）。输出 graphview 的追踪 JSON（segments、barriers、fences）。D078：写集不含任何 state/effect 键的动作标 `presentationOnly=true`，并分开两种等待（D079 澄清）：`fixedWait` = 原版 `wait(n)` 写死的秒数之和（原版规则，权威保留同样时长的空等待即与原版串行等价）；`eventWait` = 原版等的事件（`waitUntil` 的事件名）——权威不演出时改为等客户端通知或轮询状态，超时只做保护。边界：追踪器只看 Lua 状态表，看不到引擎调用；只写引擎世界（`Teleport`、`Destroy`、`Kill`、`SetUnitProperty` 等）的函数也会显示为 presentationOnly，替换前须核对引擎调用清单。
- `tools/research/seat_trace.lua` → `tools/research/seat_trace.json`：领取资源（1 类）、个人花费（1 类）、剧情钥匙（2 类，sum）、领 Boss 材料（2 类：本夜 `ConsumableRecord` sum）、示例易伤写/读（3 类 + 1 条 fence）、原版 `ResourceGainPresentation`（presentationOnly，fixedWait 0.5 s）。

## 6. 离线验收

`python tests/all.py --tier all --lua <luatex>`；本任务的条目：

| 测试 | 内容 |
| --- | --- |
| `lua/seat_state_scan` | 原版脚本全部 GameState 顶层键恰好一类，TSV 与扫描一致 |
| `lua/seat_personal` | 原版 GameStateInit 的键全部已分类；分拆规则；两席钱包互不干扰（原版 AddResource/SpendResource，Lifetime 与本夜记录随席，模板不变）；剧情钥匙一席得、全席同值（原版 IsGameStateEligible、HasResource、pairs），花一次全席归零；原版 UseConsumableItem 两席各 +1、一席领另一席不变；装备随席、工具解锁世界；世界键一张表；静止值=代表席；新的一夜；extract/compose/encode/digest；D074 分片乱序拼装、缺片不发布、摘要校验；writeEach；seatctx off/on；按身份换座 |
| `lua/seat_wallet` | 钱包版本、own.wal 发送规则、协议校验与编码、访客保留最新版本 |
| `lua/seat_trace` | 追踪器对原版钱包动作的分类与 fence，JSON 与提交的一致 |

## 7. 实机读回（trio，`tools/milestone/live-perseat.ps1`）

`.\tools\h2t.ps1 trio run --owner perseat --expect 20m --cmd "& .\tools\milestone\live-perseat.ps1 -Out <dir>"`

| 测试 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| take | 检查点 bossF，CLI 把赫卡忒推到末阶段并击杀（材料在地上），`wallet set 1 MixerFBoss N`、`wallet set 2 MixerFBoss M` | `reward take 1 <材料>` | 权威：席 1 N+1、席 2 仍 M；访客 1 HUD 显示 N+1、访客 2 显示 M，HUD 摘要 = 权威 walletDigest；木偶数 > 0、viewGuard errors 增量 0 |
| drop（p5use 合入后） | bossF，读两席钱包 | `boss kill`，两席各领自己的份额 | 两席各 +1 |

结果：

| 轮 | 结果 | 处理 |
| --- | --- | --- |
| run1 `perseat-20261202-072547` | 前态失败：推进脚本先判无敌，赫卡忒在召唤阶段一直无敌 | 改用 live-boss 的 `Push-LastStage`，抽成 `boss-common.ps1` |
| run2 | 未开始（无视频）：trio 热更新超时 | presence 分支的常驻对象格式与他人代码互不兼容（presence 已修：`STATE_SCHEMA` 不同就重启） |
| run3 `perseat-20261202-081141` | 前态推到末阶段后脚本缺 `Unit-Text` | 一并移入 `boss-common.ps1` |
| run4 `perseat-20261202-082823` | 前态完成、`wallet` 读回正确；读回脚本解析覆盖席号 | 修解析；同时发现未持有世界的席每次读钱包复制一次模板（`wrapped=3904`），改为首次读时建一次（run6 为 88） |
| run5 `perseat-20261202-085515` | 动作与钱包读回全部符合（3→4 / 7、两 HUD、摘要一致、viewGuard +0）；木偶数读回取错字段 | 改读访客 `view-status` 的 `puppets count=` |
| run6 `perseat-20261202-090619` | **全部通过**：权威席 1 3→4、席 2 仍 7；访客 1 HUD「钱包：金币 6  余烬 4」、访客 2「钱包：余烬 7」，HUD 摘要 = 权威 walletDigest（a027ac47…/f2159b47…）；木偶 17/17；viewGuard +0/+0 | — |

drop（boss kill → 两席各 +1）等 p5use 合入后跑（lead 决定 (a)）。

## 8. 根源判断与待办

- **需求矛盾**：无。D063-3（对白记录世界一份）已被 D068-1 修订为非主线按席，本分区按 D068-1。
- **原版机制不支持**：原版 `next` 绕过元表，分拆表的世界条目对 `next` 不可见（只影响 `IsEmpty`/`DeepCopyTable` 一类整表操作；钱包整表拷贝只在 StoryReset 托管，第二段处理）。
- **实现**：个人字段按玩家身份存、与 P4 同一切换点；没有补丁式特例。
- 第二段：世界购买各付原价（D058-2/D061-6/D061-7 团队视图）、主线送礼团队事件、离线上线补写（D066 补充）、StoryReset 托管逐钱包、存盘（解除关存档限制，D060-3：`Save` 前放回模板，各玩家状态写入 H2T 命名空间，序列化用 `SeatState.encode`）、中途加入复制随机玩家（D058-7）。
