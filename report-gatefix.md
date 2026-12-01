## Verdict

**Reject，复审版本 `037c0b0`。** 原探针的 12 项反例全部修复，但一次普通本席攻击仍会增加可保存的原版计数；英雄初始化失败也能向权威报告进房就绪。二者均在离线执行实际代码时复现。

原挑战提交和本次合并提交的 `tests/challenge_guest_gate.lua` 对应同一个 Git blob `02c8939acee5bb60c2b071e58306a23b6c435bf5`。原探针 12/12 通过（VFWk6joNaUgN）；全套 59 PASS、0 FAIL、10 SKIP（VXsbFDOZtK-i，34.4 秒）。新增 `luatex --luaonly tests/challenge_guest_gate_recheck.lua` 有 10 项断言失败（VY0PH_sCxmAO）。以下零售代码行号相对于本机 Content/Scripts，另注明的 SJSON 相对于 Content/Game。

## Findings

### R1 · critical · 普通攻击和部分武器掉落仍在访客本地结算

guest_gate.lua:330、351 保留 SetupHeroObject 和本席战斗输入。CombatLogic.lua:3142–3155 注册的通用 OnWeaponFired 在 3196–3197 直接增加 CurrentRun 和 GameState 的 WeaponsFiredRecord。新增探针从已安装脚本载入**整个匿名回调**，用带 H2TGuest 标记的本席英雄、无消耗法杖的一次开火事件触发，两个计数都从 0 变为 1。3261–3269 还分派武器和 trait 回调。

以本席使用 WeaponLob、没有 UnlimitedAmmo、投弹正常消失为例，WeaponLogic.lua:2060–2073 增加在途计数，WeaponData_Lob.lua:64 指定的 WeaponLobAmmoDrop 在 WeaponLogic.lua:2084–2091 直接生成带 AttachedTable 的 LobAmmoPack 并加入玩法组。它显式关闭 OnSpawn，因此拦 SetupObstacle/SetupUnit 对这条路径无效。该弹药包默认交互仍会被 UseConsumableItem 拒绝，生成和登记已经发生。置信度高，掉落是源码路径，计数有可执行复现。

### R2 · critical · D036 就绪回执可对应失败的初始化或上一次同名房间

guest_gate.lua:171–181 吞掉 helper 异常并记录 failures，369 无条件给房间写 H2TGuestStarted。探针令关键步骤 SetupHeroObject 抛错，实际执行 Client.checkRoomReady 后发送实例 1。独立第二个场景先成功启动原房；收到同名实例 2 时，view.lua:340–346 只比地图名，connection.lua:182–189 和 Gate.started（guest_gate.lua:599–602）也只核对名字及一枚布尔标记，实际使用旧房记录发送实例 2。服务器收到的是当代编号，无法从该消息再辨别客端是否初始化了当代实例。权威侧 game.lua:1080、1092 的角色检查正常。置信度高；没有观测到真实权威因此放行的频率。

### R3 · major · 从上一版热更新可把 CurrentRoom 换成实际未载入的地图

reload.lua:285–290 复用旧 gateState。guest_gate.lua:510–526 未迁移新字段。用 a345142 的 Gate.new 结构安装新版，再正常 follow，报 `guest_gate.lua:582: attempt to perform arithmetic on a nil value (field 'follows')`。581 已经替换 CurrentRoom；584 的线程和 589 的回滚都没执行。旧结构也没有 body/refusedLoads，直接发布状态会访问这些字段（739、746、751）。另一个独立的生命周期错误出现在卸载后调用先前保存的包装器时，487–490 仍通过 originals 转发，而 535 已清除 originals。探针验证 retained wrapper 的 pcall 为 false。全局槽位本身和两个 session 标志的恢复已通过旧探针。置信度高。

### R4 · major · 首房基线会接受已经发生的原版进度、迁移和配置写入

Gate.LOAD_PATH（guest_gate.lua:46）是描述表；实际安装目标取自 499–504 的五张名单。首次 StartRoom 的 311–313 才建基线。此前 RoomLogic.lua:140 调 DoPatches，guest_gate.lua:464–466 按“尚无基线”整体放行。GameState 存在时，PatchLogic.lua:28–48 写完成缓存、世界升级揭示和预言记录；EasyModeLevel ≥ 2 时 372–376 还调用未包装的 SetConfigOption 改 EasyModeIncremented 并清 LifetimeWeaponStats。条件满足时，审计的初始值已经是修改之后的值。

无 GameState 且无 CurrentRun 的自举也会经过 RoomLogic.lua:149–152、RunLogic.lua:312–323。原版 StartNewRun 在 479–487 更新命运/历史并选武器，在 502–514 初始化奖励库、创建或选择房间并调用 AddResource 发起始金钱结算。首次建立临时英雄有必要，放行这些进度调用与“只补缺省值”的描述不符。不同启动配置走不同分支；未测磁盘写入。置信度高。

### R5 · major · 摘要把生命、死亡、出口解锁等验收对象一并豁免

guest_gate.lua:144–153、675–683 略过整个 CurrentRun.Hero、CurrentRun.CurrentRoom 和 MapState。探针先取得基线，仅把 HP 置零、IsDead 置真、ExitsUnlocked 置真，再执行真实 Gate.audit，差异数为 0。这个负向对照说明 `hashDiff=none` 无法证明三项不变量，并非声称真实英雄在这次试验中死亡。置信度高。

### R6 · major · 原生地图木偶保留原版物理属性

puppet.lua:143–148 对同 id 同名对象调用的 disarm（79–89）仅关闭使用并删除三个 Lua 登记。它不更改 StopsUnits 或 StopsProjectiles。零售实例 Breakable_Chaos 在 ObstacleData.lua:854–859 继承 BaseBreakable，Game/Obstacles/Chaos.sjson:46–65 继承 1_BaseVulnerableObstacle，并显式启用 TriggerOnHit。其父类 Game/Obstacles/1_DevObstacles.sjson:247–264 设置 StopsUnits 和 StopsProjectiles 为 true。该子类同时设置 ProjectilesAlwaysPenetrate，因此仅凭这组数据不能断言弹体一定被截停；代码确实没有隔离原版挡人和命中属性。注册表修复已验证。置信度高（属性与调用），实际撞击响应未测。

### R7 · major · 资源身份校验仍缺动画、特效及弹体回退路径

单位名和缺名字的本地 id 已有核验。view.lua:267–275 的 anim 分支对已接管的原生地图对象也调用 Puppet.anim，puppet.lua:335–340 只加 clipsUnverified 再调用 SetAnimation。fx 的 name 和 g 在 349–351 直接给引擎。弹体图形查询无结果时，401–407 把原消息的名字回退成动画。协议的字符集约束不能验证这些资源是否存在或适用于该宿主。结论限于名称流到引擎入口；没有证据表明它执行任意 Lua 或导致零售引擎崩溃。置信度高。

### R8 · major · 重连后仍保留前一条流的延迟动画

view.lua:59–62 清分片与时序高水位；不会清 pendingClip。269 可为尚未创建的木偶留下动画，377–381 在同键出现时消费。若重连后仍在同一地图和相同编号的实例，Puppet.room 不会触发事后清理。新探针验证 View.reset 后旧动画仍在。原分片不一致、实体预算和跨实例早到 tick 的回归已有测试。置信度高。

### R9 · minor · 席位名消失时旧名牌继续显示

reload.lua:196–202 的名字来自 v1，英雄呈现来自 v2，两者独立到达。puppet.lua:209–216 遇到 nil 名字立即返回，已显示的上一名字不会清除。探针用已存在名牌再提供空名字，名牌仍在。正常建立、改名、木偶消失及换图有既有测试。当前自席是箭头，符合文档。置信度高，持续时间由后续流决定。

### R10 · major · 已解锁的图鉴可随本地操作写保存记录

CodexLogic.lua:166–175 从独立 OnControlPressed 打开图鉴。可打开图鉴并选到未读条目的情况下，450、476–494 更新 CodexStatus.SelectedEntryNames 和 GameState.CodexEntriesViewed。UI 在 256–261、401 自己 AttachLua，绕开地图对象的 SetupObstacle；Gate.INTERACT 没有拦截这条路径。另有 InteractLogic.lua:861–872 的消耗品直接 AttachLua 并保留自定义 OnUsedFunctionName，说明“只有 SetupObstacle/SetupUnit 才绑定可分派的数据”并不成立。未把清单缺失的约 60 个名字一概认定为可达。置信度高，需满足图鉴解锁及输入条件。

## Criteria checked

| 首审项 | 复审结果 |
|---|---|
| F1 加载前预言/成就 | 具体两个入口与 UnlockAchievement 已封堵；首房基线前仍有 R4。 |
| F2 Hub 过门 | 原报告的 Hub 事件表、DeathAreaSwitchRoom 和普通 LoadMap 路径已封堵。 |
| F3 本席不推进玩法 | 原闪身偏好和 SacrificeHealth 已封堵；普通攻击和其他本地操作仍有 R1、R10。 |
| F4 follow 计数及 RNG | 新建状态走 minimalRoom，原三项断言全过；跨旧版本热更另见 R3。 |
| F5 木偶隔离 | 原喷泉注册已修；原生属性仍有 R6。 |
| F6 卸载与审计 | 原标志和安装序号已修；R3、R5 限制热更和审计。 |
| F7 房间时序 | 原重复跟房、实例倒退已修；新 D036 实例就绪凭据见 R2。 |
| F8 资源/身份 | 部分修复，见 R7。 |
| F9 分片/事件 | 原分片、tick 过滤已修；跨连接事件清理仍有 R8。 |
| F10 本席缺坐标 | 已避免对齐和减法异常，并抑制同 tick 重复绘制错误。缺坐标帧仍可能被接收；消费端稳定性已改善。 |

## 攻击过但未发现独立问题的方向 / 未核验

- UpdateTimers 拒绝原版玩法计时，也抑制 RunLogic.lua:2622–2642 的计时型 trait 到期演出。Main.lua:447–449、482、493–495 独立维护世界时钟和线程调度；没有证据表明这个拒绝动作会冻结整个插值或渲染。
- 平台清单中能确认一个遗漏。PresentationBiomeH.lua:1–3、CombatPresentation.lua:2619 等使用 ClipEvent 记录带 steam 图标的事件；guest_gate.lua:102–108 没有这个入口。小写 savebinary 也不可能由“大写未定义调用”清单穷举，但找到的实际保存调用在已包装的 Save 内（SaveLogic.lua:244）。未证实访客在上述测试中向 Steam 发出事件或写盘。SetConfigOption 的具体非呈现调用见 R4；摄像机的 FullscreenEffectGroup 调用本身不构成进度写入。
- 未启动游戏或操作 GUI。平台回执、真实存档、物理接触与像素效果均未作本轮实机断言。新增探针是挑战证据，不纳入默认绿色套件；被审实现保持原样。
