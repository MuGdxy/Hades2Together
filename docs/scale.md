# 按人数缩放难度与中途加入复制（D058-7）

依据：D058-7（用户定稿：难度随人数提高，敌人血量/攻击做成配置项，目前只按在线人数放大血量；中途加入的新玩家随机复制一名在线玩家的个人状态）、D086（系数在每场战斗开始时锁定，战斗中不调整）、D087（新玩家只在十字路口入座）、D088（玩家带自己的个人闭包进出）、D080（唯一的在线状态）、D029（与已删除的旧遗留规则无关：新实现走配置、在权威端按原版数据乘系数）。原版出处为本机 Steam `Content/Scripts`（v1.143476）。

## 1. 配置

`src/config.lua`：

```lua
scale = {
  enabled = true,
  hp = { 1.0, 1.5, 2.0, 2.5 },      -- 第 n 项 = n 人在线时的血量系数
  damage = { 1.0, 1.0, 1.0, 1.0 },  -- 第 n 项 = n 人在线时敌人打英雄的伤害系数（默认不放大）
},
```

- 在线人数多于表长时用最后一项；缺项或非法值退回其下最近的一项，再不行为 1；无人在线按 1 人算（D084：权威保持原状等待）。`enabled = false` 时两个系数都是 1。
- 热更新重读（`src/main.lua` 的可热改键）；新系数从下一场战斗开始生效（D086，见 §3）。
- 读回：权威 `status.txt` 的 `scale` 行（控制页“实时”原文里可见），控制台/CLI `scale status` 另列每个敌人一行（`trio scale status` 同时读回两个访客视图里的同一批敌人）：

```
scale enabled=true online=<现在在线> table=hp:1,1.500,2,2.500;damage:1,1,1,1 battle=<进行中战斗的锁|none> locks=<锁id>:<房间>/<开战遭遇>:online=<开战时人数>:hp=<系数>:damage=<系数>:encounters=<共用此锁的遭遇数>:units=<用此锁的单位数>,... prepared=<n> pending=<n> applied=<n> inherited=<n>
unit id=<id> name=<名> hp=<Health> maxHp=<MaxHealth> pct=<Health/MaxHealth> armor=<HealthBuffer> maxArmor=<MaxHealthBuffer> base=<乘系数前的 MaxHealth 数据> k=<该单位的系数> damage=<伤害系数> lock=<锁id|pending> boss=<b> eligible=<规则是否适用>
```

## 2. 血量：在原版 SetupUnit 的血量段之前乘数据

规则在 `src/gameplay/enemy_scale.lua`（纯数据），接入在 `src/hack/enemy_scale.lua`（Game 部件，只在权威）。

- **哪些单位**：与原版“敌人生命”誓约（`EnemyHealthShrineUpgrade`）作用的单位完全相同——`UseShrineUpgrades == true` 且有 `MaxHealth`（`RoomLogic.lua` `SetupUnit` 的血量段）。即全部敌人、精英与守卫；NPC、盟友（`UseShrineUpgrades = false`）、可破坏物（`MaxHealth = 0`）与英雄不受影响。读回 `eligible=`。
- **何时、乘什么**：原版 `SetupUnit` 在血量段之前最后一步调用 `ApplyEnemyTraits(currentRun, unit)`（全游戏只此一处调用）。包装注册表在它之后一层（owner `scale`）把单位的血量数据 `MaxHealth`、`HealthBuffer`、`HealthBufferBonus` 以及各 AI 阶段的 `NewMaxHealth`（含誓约版 `EMStageDataOverrides.NewMaxHealth`）乘系数；紧接着原版血量段照常计算（敌人生命誓约倍率、`Health = MaxHealth`、护甲倍率与加成），中间没有任何调用。结果恒为“系数 × 原版结果”。
  - 为什么是这一点（两次更早/更晚的实现都被证伪）：
    1. 调用 `SetupUnit` 之前乘：原版 `SetupUnit` 内部会用绝对值覆盖血量——单位的 `SetupEvents`（如克洛诺斯 `OverwriteSelf { MaxHealth = 22000 }`，`EnemyData_Chronos.lua`）、梦境 `DreamBiomeData.DataOverrides`、精英属性。离线测试里克洛诺斯读回 22000（未放大）。
    2. `SetupUnit` 返回之后乘：`SetupUnit` 会等待——出场演出 `UnitActivatePresentation`（血量段之前）和 `SetupAI` 的 `AIWakeDelay`（血量段之后，单位已可被攻击）。实机第 2 轮读回到 `hp=nil` 的半初始化守卫兵（`Guard`），说明返回点可能晚于单位参战。
    `ApplyEnemyTraits` 之后：所有覆盖已经写完、出场演出的等待已经过去、血量段尚未开始。离线测试 `AIWakeDelay` 一项钉住：等待时单位已是放大后的血量。
  - 阶段表：守卫换阶段时原版写 `boss.MaxHealth = aiStage.NewMaxHealth`（`EventPresentation.lua`、`PresentationBiomeI.lua`、`PresentationBiomeQ.lua`），所以阶段表里的绝对血量同样乘系数。只写单位自己的表：子表若与 `EnemyData[名]` 是同一张（未深拷贝）先复制再写，从不改原版数据模板。
  - 同一张单位表被原版再次 `SetupUnit` 时保持已有系数（`unit.H2TScale` 记录，不叠乘）。读回 `base=` 是乘系数前的 `MaxHealth` 数据（覆盖之后、誓约倍率之前；没有誓约时就是原版最终值）。
- **守卫阶段血线不受影响**：阶段结束条件是 `MaxHealth` 的分数（`AIEndHealthThreshold`、`AIEndGroupHealthThreshold`），`boss` 工具的 `lines=` 读回也是分数。

## 3. 每场战斗开战时锁定（D086）

用户决定 D086：系数在战斗（遭遇）开始时按当时在线人数确定并锁定，这场战斗中的所有敌人（后续波次、召唤、守卫各阶段）都用它；战斗开始后血上限不再改变，中途退出或加入都不调整；下一场遭遇开始时再按当时人数定。（此前一版“人数变化时在场敌人按比例调整”已按 D086 删除。）

- **一场战斗**：原版 `StartEncounter` 运行整场遭遇，期间该遭遇在 `CurrentRoom.ActiveEncounters` 里（`RoomLogic.lua` `StartEncounter`：开始时插入，结束时 `RemoveValueAndCollapse`）。包装注册表在 `StartEncounter` 之前一层（owner `scale`）：本房没有进行中的、已锁定的遭遇时，这次开始就是一场新战斗，按 D080 在线人数取锁（`online/hp/damage`）；有进行中的战斗时（守卫阶段召唤的 `SpawnedEncounter`，`EnemyAILogic.lua` 用 `thread(StartEncounter, ...)` 开始；同房的第二个遭遇），新遭遇共用这把锁（读回 `inherited`）。遭遇到锁的对应放在权威自己的弱键表里，不写进原版遭遇表（原版存档会带上它）。
- **单位**：战斗进行中原版 `SetupUnit` 设置的单位，在 §2 的那一点按本场锁乘系数（`lock=<id>`）。没有战斗进行时设置的单位（预置单位、在遭遇开始前出场的守卫）标为 `pending`，保持原版血量；本房下一场战斗取锁时一次性套上（当前血量、最大血量、护甲、最大护甲、阶段 `NewMaxHealth` 乘同一系数，百分比不变，与原版萨蒂尔放大 `PolymorphEnlargeApply` 同样的就地缩放），之后不再改变（读回 `applied`）。
- 人数变化不触发任何调整；`scale` 行的 `online` 只是现在的在线数，`locks` 是最近 8 把锁。

## 4. 伤害（配置项，默认不放大）

系数不为 1 时在单位上加一条原版出伤修正 `{ Name = "H2TScaleDamage", PlayerMultiplier = d, Multiplicative = true }`（`CombatLogic.lua` `CalculateDamageMultipliers`）：只作用于受击者是英雄的伤害（席位上下文里 `CurrentRun.Hero` 就是受击席的英雄，D047 P1），乘法叠加不被其他加法修正稀释。人数变化时原地改这一条的倍率。

## 5. 新玩家只在十字路口入座（D087）与中途加入复制（D058-7）

用户决定 D087（修订版）：只有在十字路口（`Hub_Main`/`Hub_PreRun`）才能加入新玩家；一夜进行中的任何房间都只允许名册内身份断线重连，新身份排队直到队伍回到十字路口才入座，入座时按 D058-7 复制状态。lead 定的边界：名册 = 会话名册或房主世界里已建档的身份（D083 恢复、存档导入）；全新世界（本权威没有从 H2T 存档恢复、没有从存档导入身份、还没写过 H2T 存档）里最先到的身份组成队伍。

- **规则**：`protocol/session.lua` `Session.admit(session, name, facts)` → `known`（名册或世界已建档，随时）| `hub`（权威在十字路口）| `fresh-world`（全新世界）| 排队原因 `night` / `loading`（权威还没有世界）。事实由 `Game:JoinFacts`（`hack/seat_context_game.lua`）给出：十字路口按权威当前地图是否在原版 `HubRoomData` 里（`HubRoom.isMap`：`Hub_Main`、`Hub_PreRun`，以及首次死亡回营时的 `Flashback_Hub_Main`），已建档按个人状态库（不含占位席），全新世界见上；判定前先完成一次 H2T 恢复判定，免得在随后会被恢复替换的世界上放人。
- **服务器入座处**（`authority/server.lua`）：新身份的 hello 不入座，回 `queue {reason}`（`protocol/messages.lua`），连接保持（不算握手超时）；每次网络步重新判定，可以时入座并回 `welcome`。同名只排一个；排队中的连接发来的帧一律拒绝（`queued: no seat yet`）。读回 `status.txt` 的 `join queued=<名>:<原因>:<已等秒数>,... last=<名>:<known|hub|fresh-world|queued:<原因>>[:<席>],...`。
- **客户端**（`client/connection.lua`、`client/play.lua`）：收到 `queue` 记下原因，不再按欢迎超时断开重连，连接状态 `queued`、原因 `queued:<原因>`；`welcome` 到达即入座。
- 控制台 `player add`（开发用，无客户端的名册席）不经过这道门；没有游戏世界可问的服务器（只测网络的离线夹具）不设门，读回 `open`。
- **复制**（perseat 已实现）：新身份第一次被用到时（`playerOf`），在在线、已有状态的其他玩家中按身份哈希选一名，深拷贝其个人分区（世界条目除外）；没有可复制的人时用模板。读回 `seatPersonal copied=<n> origins=<身份><来源>,...`（`trio wallet` 末行）。离线：`tests/seat_personal.lua`。

## 6. 测试

- 离线（local 层，原版脚本）：`tests/enemy_scale.lua`（`python tests/all.py -k enemy_scale`）：配置取值；原版 `SetupUnit` 下 1/2/3 人的 `MaxHealth`、`SetupAI` 等待时已放大、与敌人生命誓约叠加、护甲与遭遇护甲加成、NPC 不缩放；克洛诺斯（`SetupEvents` 覆盖血量）的 `MaxHealth`、阶段 `NewMaxHealth` 与誓约版覆盖、血线分数不变、原版数据模板不变；D086：开战按当时人数锁定、战斗中人数变化不改在场与后续波次、召唤遭遇共用锁、下一场重新锁定、开战前出场的单位在开战时一次性套上且百分比不变、死亡单位不动；伤害系数经原版 `CalculateDamageMultipliers` 只放大打英雄的伤害，每场固定；关闭时不缩放。
- 离线：`tests/join_gate.lua`（`python tests/all.py -k join_gate`）：`Session.admit` 规则表；服务器把夜里的新身份挂起（`queue`、无席、不握手超时、读回）、回到十字路口即入座、名册内身份随时重连、排队中的帧被拒、同名只排一个、无世界时 `loading`；`Game:JoinFacts` 读十字路口、全新世界、H2T 恢复、首次保存；客户端收 `queue` 不断开、`welcome` 入座。
- 离线（D088）：`tests/closure.lua`（原版世界 + 真实席位上下文）：剔除规则、编解码与篡改拒绝、分片；带闭包加入覆盖个人记录且世界键/剧情钥匙/主线句不写入；离开时闭包只含个人键；CLI 指定克隆与默认随机；窗口文件写入/带一次/改名 adopted、Saved Games 路径拒绝；`Play` 带一次、收回执改名、离开写文件、不重连。`tests/join_gate.lua` 的 L/C：服务器拼片→采纳→回执，leave 只发给该席并断开、该席离线；客户端拼片与回执。
- 实机：`tools/trio/live-scale.ps1`（`trio run` 内），见 §7；D088：`tools/trio/live-closure.ps1`（K1–K5），见 §7。新身份用 `tools/trio/newcomer.lua`（texlua + luasocket 的真实网络客户端：真实 hello、排队/入座读回、入座后按 D080 持续发 `up` 帧）。

## 7. 实机读回

trio 第 2 套，录像发布在展示页（`--key scale/live`、`scale/closure`，同类型只保留最新）。真实 Saved Games 13 个文件前后一致（每次 `trio run` 的比对）。

D086/D087（`tools/trio/live-scale.ps1`，13/13）：

| 项 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| D1 | 重置到安全房，席 2 离线（1 席在线） | `trio enter F_Combat01` | 锁 `F_Combat01/FIntroFight online=1 hp=1`；Brawler 255/255，k=1 |
| D2 | D1 + `strike 1 200`（Brawler 55/255） | `trio net 2 rejoin`（2 席在线） | Brawler 仍 55/255、锁不变；两访客读到同一 mhp |
| D3 | D2（2 席在线，本场按 1 人锁定） | `trio env kill-all`（下一波） | 4 个 Guard 60/60，k=1，同一把锁 |
| D4 | 两席在线 | `trio enter F_Combat02` | 新锁 `online=2 hp=1.5`；Screamer 130→195；两访客一致 |
| B1 | 无 | `reset new F_Boss01 --preset P2`，开场对白由 CLI 推进 | Hecate 6050→9075（锁 online=2）；血线 `1:0.66,3:0.33,5:0` |
| B2 | B1 + `boss hp 70%` | `trio net 2 leave` | Hecate 6353/9075 不变 |
| B3 | B2 | `trio net 2 rejoin` | 不变；两访客一致 |
| B4 | B3 | `trio boss phase 2` | 第 2 段，pct 0.6599 ≤ 0.66；4 个召唤 LightRanged 70→105，沿用守卫的锁（inherited=1） |
| J1 | F_Boss01（一夜中） | 新身份 Newcomer 的 hello（`newcomer.lua`） | `queued reason=night`，不入座，`join queued=Newcomer:night` |
| J2 | J1 | `net 2 leave` + `rejoin` | `Guest2:known:2`，Newcomer 仍排队 |
| J3 | 席 1 777、席 2 333；两席 1 点生命，席 1 倒地 | `trio hurt 2 5`（原版回营） | 权威到 `Flashback_Hub_Main`（首次死亡的十字路口，在原版 `HubRoomData` 里）；`Newcomer:hub:3` 入座，钱包复制自 Guest1（777） |
| J4 | J3 | `wallet set 3 MetaCurrency 5` | 席 3 = 5，Guest1 仍 777 |
| J5 | J3 | newcomer 关闭连接 | 席 3 `offline/closed` |

D088（`tools/trio/live-closure.ps1`，5/5）：

| 项 | 前态 | 动作 | 后态读回 |
| --- | --- | --- | --- |
| K1 | 席 2 世界 MetaCurrency=333、离线；访客 2 的闭包文件（`tools/trio/closure.lua make`）：MetaCurrency=4242 + 剧情钥匙 HadesSpearPoints + 世界键 WorldUpgrades + 主线句 CerberusBossOutro01 + 个人句 | `trio net 2 rejoin` | 席 2 MetaCurrency=4242、个人句 true；主线句/世界键/世界库存不变；`dropped=3`；访客 `closureFile state=adopted`，文件改名 `.adopted` |
| K2 | 席 2 MetaCurrency=555 | `trio leave 2` | `Guest2.h2tclosure` 45 个个人键、`notPersonal=none`、MetaCurrency=555、无剧情钥匙/世界键/主线句；摘要与权威发出的一致；席 2 `offline/closed` |
| K3 | K2 | `trio net 2 rejoin` | 带回一次并采纳，MetaCurrency 仍 555，文件改名 |
| K4 | 席 1 777、席 2 333，两席倒地回营（Hub_Main） | 全新身份 Newcomer 加入 | 入座，默认随机克隆 Guest1（777） |
| K5 | K4；`trio clone Picked 2`（按身份哈希默认会选 Guest1） | 全新身份 Picked 加入 | `Picked<Guest2`，钱包 333 |

调试中发现并在根源处修掉的（每轮都录像发布）：调用前乘数据被 `SetupEvents` 覆盖、`SetupUnit` 返回点晚于单位参战（§2）；残缺闭包删键致原版报错（§8）；规范文本按进程 locale 排序致跨进程摘要不一致（下）；守卫开场对白挡住战斗（前态用 CLI 推进）；测试脚本本身的问题（PowerShell 单元素数组的 `.Count`、`$Matches` 被覆盖、同名变量）。

**跨进程摘要（`gameplay/seat_state.lua`）**：`SeatState.encode` 原来用 Lua 的字符串 `<` 排序键，它是 C 的 `strcoll`，随进程 locale 变化：游戏进程不分大小写（`NPCInteractions` 与 `NewKeepsakeItem` 的顺序与字节序相反），离线 Lua 按字节。现在按字节比较，所有摘要与进程、窗口语言（D065）无关（`tests/closure.lua` 切换 collate locale 比较）；旧版本写下的 H2T 存档摘要恢复时会报一次 digest mismatch。

**边界（不在本任务修）**：回营后访客不跟进十字路口（hub 任务）；trio run 结束时自动重启恢复。

## 8. 玩家带自己的状态进出（D088）

用户决定 D088：玩家带自己的个人闭包进出会话；加入时剔除影响主线的部分再覆盖该世界里这名玩家的个人记录，没带就用世界里存的，全新号才克隆；克隆默认随机，CLI 可指定。

- **个人闭包**（`src/gameplay/closure.lua`）：一名玩家个人分区的完整自洽的一份——perseat 分区表的 `SeatState.extract`：GameState 的个人顶层键，原版字段名与路径，分拆表只含个人条目（剧情钥匙、工具解锁、主线对白记录不在其中）；本夜记录不在其中。文档用 `gameplay/value_graph.lua` 文本：`{ kind = "h2tclosure", version = 1, identity, savedAt, GameState, digest }`，摘要不符一律拒绝；文本头 `h2t-graph 2` 是按字节排序摘要的格式，读到 `h2t-graph 1` 报“old format”。格式用原版字段名，为将来从原版个人存档导入/导出回原版存档留出接口（`.sav` 导入需要引擎存档解码，本段不做）。
- **退出**：访客发 `leave`（`Play:leave`，CLI `trio leave <席>` 经访客探针调用同一函数）→ 权威（`hack/closure_link.lua` `Game:ClosureParts`）把该席的个人分区做成闭包，分片只发给该席窗口，然后结束连接（该席离线 closed）；世界与主线状态一概不出去。窗口写 `<USERPROFILE>\Hades2Together\closures\<身份>.h2tclosure`（`client/closure_file.lua`：目录不存在时用 Hell2Modding 的 `rom.path.exists`/`rom.path.create_directory`（加载器里绑定的 `lua::path::create_directory`，已在 d3d12.dll 核实）创建，读回 `dir=exists|created|failed:<原因>`；没有 `rom.path` 的离线夹具不创建目录；先写 .tmp 再改名；落在任何 Saved Games 下一律拒绝，与权威自己的存档同一守卫 `hack/h2t_save.lua` `pathAllowed`）。这是访客侧唯一的持久化（D040 其余照旧）；trio 每次 run 的真实 Saved Games 比对覆盖它。窗口在 `Play:rejoin` 之前不重连。
- **加入**：入座后窗口若有未用过的闭包文件就发一次（分片）；权威 `Game:AdoptClosure` 先按分区表剔除（世界键、剧情钥匙、主线记录：`Closure.strip`，读回 `dropped=` 列出被剔除的路径），再算出用闭包覆盖该身份个人记录的写操作（闭包带的键整值替换，分拆表逐条目设置并删去闭包里没有的个人条目；闭包没带的键保留世界里的值：完整的闭包带全部键，残缺的闭包——旧版本或手写——不能让原版缺表。实机第 1 轮一个只有 3 个键的闭包曾删掉其余键，原版 AudioLogic 因缺 LastPlayedRandomLines 报错），经唯一写入口 `Game:SeatPersonalApply`（`Personal.applyOps` 再按分区拒绝任何世界路径）写入，回 `closureAck`；窗口收到 `adopted` 把文件改名为 `.adopted`，所以崩溃重连不会用旧闭包盖掉世界里更新的记录（没有新闭包就用世界里存的）。
- **克隆**：全新身份第一次被用到时按 D058-7 复制一名在线玩家（默认按身份哈希随机）；`clone <名> <席|身份|random>`（控制台、`trio clone`）预先指定来源，该玩家在线且有状态时用它。
- **读回**：权威 `status.txt` 每席一行 `closure seat=<s> sent=<n> lastSent=<id>:<身份>:<字节>:<摘要> adopted=<n> lastAdopt=adopted:<身份><<闭包里的身份>:applied=:refused=:dropped=:<摘要>|refused:<原因> dropped=<路径,...>`；访客 `view-status.txt` 的 `closureFile state=none|sent|adopted|refused|written|write-failed sentId= sentBytes= sentDigest= ack=<result:applied:refused:dropped> path= bytes= digest= keys= dir= why=`。
- **协议**（`protocol/messages.lua`）：`closure {id,i,n,s}`（双向，每片 ≤ 48 KB，最多 64 片）、`closureAck {id,result,applied,refused,dropped}`、`leave {}`；访客发送白名单加 `closure`、`leave`。

## 9. 交接（2026-12-02，额度收尾）

**已完成并验证**（分支 h2t-scale，已合入 h2t-development 2cd88f1，冲突两边行为都保留）：
- D058-7/D086 敌人按开战人数锁定缩放（§1–§4）：离线 `tests/enemy_scale.lua`；实机 `tools/trio/live-scale.ps1` 13/13（最终树第 12 轮，`scale/live`）。
- D087 新玩家只在十字路口入座（§5）：离线 `tests/join_gate.lua`；实机同上 J1–J5。
- D088 个人闭包进出（§8）：离线 `tests/closure.lua`、`tests/join_gate.lua` L/C；实机 `tools/trio/live-closure.ps1` 5/5（`scale/closure`）。
- lead 审核后的补充：value_graph 头 `h2t-graph 2`，旧格式明确报 old format（`tests/h2t_save.lua`、`tests/closure.lua`）；闭包目录只走 Hell2Modding `rom.path.exists/create_directory`（d3d12.dll 中核实），读回 `dir=`，实机 K2 要求 `dir=created`（这一改动之后 live-closure 没有再跑一轮实机）；插件同步按目标 `main.lua` 是否认识 sync.hold 决定它最先或最后写入（`tools/dual/plugin.ps1`，`tests/dual_sync.ps1` 新增 A→C/C→A，旧顺序 5 项失败），第 1 套实测：同步 h2t-development（删掉本分支文件）与同步回本分支各 reload 一次成功，三实例日志无 `Lua load failed`，各有一次 `reload deferred`。
- 全量 `python tests/all.py --tier all`：合并前最终树 94/0；合并后的全量（all-tests-5）101 PASS / 2 FAIL：`serialtrace_stock`（serialcheck 修）与 `dual_reset`（检查点文件头改为 h2t-graph 2，测试已在 53f3835 更新，单跑通过）。

**做了一半 / 没做**：
- h2t-development 之后又前进到 716cba4（serialcheck 二段等），本分支未再合并；lead 合入时可能在 server.lua/connection.lua/guest.lua/menu.lua/seat_context_game.lua/main.lua/tests/run.lua/docs 再有冲突，都是两边新增，按“都保留”解决（main.lua 的可热改键列表取并集，加 `scale`）。
- 闭包 `dir=created` 的实机读回尚未跑（下一步：`trio run --owner scale --trio 2 --expect 30m --cmd "& .\tools\trio\live-closure.ps1 -Out <dir> -Publish"`）。
- 原版 `.sav` 个人存档导入/导出：只留了接口（闭包用原版字段名），需要引擎存档解码。
- 伤害系数只做了离线验证（默认 1）。

**已知问题 / 边界**：
- 回营后访客不跟进十字路口（hub 任务）；trio run 结束时自动重启恢复。
- 旧版本写下的 H2T 存档恢复时报 old format（开发期，lead 已接受）。
- 控制台 `player add` 不经过 D087 的门（开发用，lead 已接受）。

**怎么复现**：离线 `python tests/all.py -k enemy_scale|join_gate|closure|dual_sync|h2t_save`；实机两个脚本见 §7，均在 `trio run` 内运行；新身份客户端 `tools/trio/newcomer.lua`，闭包前态/读回 `tools/trio/closure.lua make|show`。
