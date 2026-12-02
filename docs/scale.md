# 按人数缩放难度与中途加入复制（D058-7）

依据：D058-7（用户定稿：难度随人数提高，敌人血量/攻击做成配置项，目前只按在线人数放大血量；中途加入的新玩家随机复制一名在线玩家的个人状态）、D080（唯一的在线状态）、D029（与已删除的旧遗留规则无关：新实现走配置、在权威端按原版数据乘系数）。原版出处为本机 Steam `Content/Scripts`（v1.143476）。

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
- 热更新重读（`src/main.lua` 的可热改键）；新系数在下一个权威步生效，在场敌人随之按比例调整（见 §3）。
- 读回：权威 `status.txt` 的 `scale` 行（控制页“实时”原文里可见），控制台/CLI `scale status` 另列每个敌人一行（`trio scale status` 同时读回两个访客视图里的同一批敌人）：

```
scale enabled=true online=2 hp=1.500 damage=1 table=hp:1,1.500,2,2.500;damage:1,1,1,1 units=3 prepared=5 rescaled=6 changes=2 last=hp:1->1.500,damage:1->1,online:2,units:3
unit id=<id> name=<名> hp=<Health> maxHp=<MaxHealth> pct=<Health/MaxHealth> armor=<HealthBuffer> maxArmor=<MaxHealthBuffer> base=<乘系数前的 MaxHealth 数据> k=<该单位当前系数> damage=<伤害系数> boss=<b> eligible=<规则是否适用>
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

## 3. 人数变化：在场敌人按比例调整（保持百分比）

设计：**已在场的敌人也调整**，当前血量、最大血量、护甲、最大护甲按同一比例（新系数/旧系数）缩放，血量与护甲百分比不变；之后生成的敌人直接用新系数。

理由：
1. 原则是“难度随在线人数”，一房间里人数变了而敌人不变，会让中途掉线的剩余玩家面对按多人配置的满血敌人（或中途加入时敌人按少人配置），与规则本身矛盾；只影响新敌人时，守卫房（整房只有一个守卫、开局即生成）的缩放在中途加入/掉线时完全失效。
2. 保持百分比不改变战斗进度：已经打掉的比例保留，阶段血线（分数）、群体血条比例、AI 的“血量低于某比例”判断（`EnemyAILogic.lua` 的 `ForceUnderHealthPercent` 等）都不跳变，不会因缩放触发或跳过换阶段。
3. 原版自己有同样的就地缩放先例：萨蒂尔放大（`PowersLogic.lua` `PolymorphEnlargeApply/Clear`）同时乘 `MaxHealth`、`Health`、`MaxHealthBuffer`、`HealthBuffer`。

实现：在线人数只读 D080 的唯一在线状态（`Game:OnlineSeats()`，含 suspect）。系数只在权威步（`Game:UpdateEnemyScale`）改变一处；其间原版生成的单位都按“当前生效系数”乘，所以场上单位始终是同一系数。系数变化时遍历 `ActiveEnemies` 中未死的已缩放单位，按各自记录的系数换算；遭遇的群体血条（`SetupGroupHealthBar` 对成员 `MaxHealth` 求和）的 `GroupMaxHealth`/`GroupHealth` 乘同一比例。死亡单位不动。

## 4. 伤害（配置项，默认不放大）

系数不为 1 时在单位上加一条原版出伤修正 `{ Name = "H2TScaleDamage", PlayerMultiplier = d, Multiplicative = true }`（`CombatLogic.lua` `CalculateDamageMultipliers`）：只作用于受击者是英雄的伤害（席位上下文里 `CurrentRun.Hero` 就是受击席的英雄，D047 P1），乘法叠加不被其他加法修正稀释。人数变化时原地改这一条的倍率。

## 5. 中途加入复制（perseat 已实现，本任务核对）

`src/hack/seat_personal.lua`：新出现的身份第一次被用到时（`playerOf`），在在线的、已有状态的其他玩家中按身份哈希选一名（同一身份重来选同一人），深拷贝其个人分区（钱包、个人进度、装备……世界条目除外）；没有可复制的人时用模板（房主存档本人）。读回 `seatPersonal copied=<n> origins=<身份><来源>,...`（`trio wallet` 末行）。离线：`tests/seat_personal.lua`（第三人加入复制两人之一、复制非共享、选择稳定）。实机读回见 §7 C1–C2。

## 6. 测试

- 离线（local 层，原版脚本）：`tests/enemy_scale.lua`（`python tests/all.py -k enemy_scale`）：配置取值；原版 `SetupUnit` 下 1/2/3 人的 `MaxHealth`、`SetupAI` 等待时已放大、与敌人生命誓约叠加、护甲与遭遇护甲加成、NPC 不缩放；克洛诺斯（`SetupEvents` 覆盖血量）的 `MaxHealth`、阶段 `NewMaxHealth` 与誓约版覆盖、血线分数不变、原版数据模板不变；人数变化时血量/护甲百分比与群体血条比例不变、新生成单位用生效系数、死亡单位不动；伤害系数经原版 `CalculateDamageMultipliers` 只放大打英雄的伤害；关闭时不缩放。
- 实机：`tools/trio/live-scale.ps1`（`trio run` 内），见 §7。

## 7. 实机读回

（见下方运行记录。）
