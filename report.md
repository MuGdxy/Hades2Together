## Verdict

**Reject。** 对 `3c012e1..a345142`，一次普通换房就会增加本地 run 计数。有资格完成预言的访客还会在 StartRoom 前改写 GameState。基线为 51 PASS / 0 FAIL / 10 SKIP（27.2 秒）。独立挑战探针有 12 项断言失败（1 秒）。

## Findings

以下零售文件行号均相对于已安装的 Hades II/Content/Scripts。复核命令为 `luatex --luaonly tests/challenge_guest_gate.lua`。探针调用磁盘上的完整原版函数，用内存中的 run、房间和引擎接口替身观察副作用。

### F1 · critical · 房间加载直接完成预言、申请平台成就

门禁仅包装 guest_gate.lua:20–38 的目标。RoomLogic.lua:225–236 在两个被包装的房间入口之前执行 CheckQuestStatus 并启动 CheckProgressAchievements。预言系统已解锁且完成条件成立时，QuestLogLogic.lua:612–627 写 QuestStatus 和 QuestsCompleted；Silent 只跳过等待和演出。探针读回 `eligible quest completion expected=nil actual=Complete`。AchievementLogic.lua:17–29 对符合条件的成就调用 UnlockAchievement 并改写 GameState.AchievementsUnlocked。SaveLogic.lua:1–6 将 GameState 列为保存数据。置信度高；平台是否回执、磁盘是否变化未实测。

### F2 · critical · 跨路口房间会走原版过门

RoomLogic.lua:248–254 遇 HubRoomData 走 OnLoadEvents 或 DeathAreaRoomTransition。Hub_Main 的 DeathLoopData.lua:24–28、105 指向 StartDeathLoop；DeathLoopLogic.lua:272–276 增加 GameState.BiomeVisits.Hub 并进入房间。DeathAreaRoomTransition 在 353、368、375–378 安装英雄、事件、交互物和触发器。使用满足剧情条件的 Hub_PreRun 门时（DeathLoopData.lua:4467–4475），DeathAreaSwitchRoom 在 DeathLoopLogic.lua:310 请求保存，随后在 328 直接 LoadMap；中间没有 LeaveRoom 或依据保存返回值退出的判断。guest_gate.lua:20–38 的包装挡住保存请求仍会放行换图。置信度高，覆盖访客已在 Hub 中的情况。

### F3 · major · 本席冲刺写入可保存状态，生命扣费绕过无敌

guest_gate.lua:175、193 恢复原版英雄武器和输入。首个允许输入的闪身触发 WeaponLogic.lua:295–305 的 CheckAutoSprint 线程，在 124–129 写 GameState.SprintAutoHoldDetected。原版函数探针读回 true。普通奔跑还会按配置启动耗魔线程、冲刺 trait 回调（WeaponLogic.lua:92–114）。对带生命费用、通过使用检查的门或消耗品，RoomLogic.lua:810–812、InteractLogic.lua:1071 使用 DeductHealth，InteractLogic.lua:1280–1289 直接扣 HP 并更新伤害记录。探针先断言 H2TGuest 无敌标记已设置，再调用同一扣费函数，实际 HP 从 30 降到 27。普通伤害自身会检查无敌；未观察到英雄死亡。置信度高。

### F4 · critical · follow 每次创建房间都会推进本地 run

guest_gate.lua:276 调用原版 CreateRoom。RunLogic.lua:609–622 的两个 skip 标志管辖选择分支；624–646 继续抽取房间特性，744–746 增加整个 run 和离开房间的 RoomCreations。RandomLogic.lua:120–125 对非 nil 概率使用进程全局 RNG，包括零概率。探针一次 follow 后两项计数均由 0 变为 1，最小房间数据仍发生 2 次抽样。tests/guest_view.lua:447 的 CreateRoom 替身只返回名字。另在 LoadMap 报错时，guest_gate.lua:279–289 也未恢复先前 CurrentRoom。置信度高；RNG 观察仅限访客进程，未发现影响独立权威进程的证据。

### F5 · critical · 被接管的地图对象继续参与玩法

RoomLogic.lua:213–223 对预置对象执行 SetupObstacle；RunLogic.lua:2305–2313、2322–2324 将其绑定 Lua、加入 ActiveObstacles 并登记必用对象。以原版 HealthFountain（ObstacleData.lua:1326–1332）为例，puppet.lua:95–99 接管同名同 id 对象后只 Activate 并立即返回。探针先执行原版 SetupObstacle，再走 Puppet.ensure，读回 `native puppet in required registry expected=false actual=true`。该路径也没有 UseableOff。原版 OnUsed 在 InteractLogic.lua:314–315、342–343 记录使用并分派交互，292–298 写 GameState.UseRecord；喷泉还可改变 trait（763–782）。对新生成的障碍物，RunLogic.lua:2174–2194 的 OnSpawn 同样可以转 SetupObstacle。置信度高；具体引擎碰撞结果另待实测。

### F6 · major · 退出访客模式遗留会话标志；热更破坏首次安装审计

guest_gate.lua:143–145 设置 BlockSpawns 和 BlockHeroDeath，252–259 卸载时只撤回英雄无敌标志和函数包装。探针在卸载后读回两项均为 true。零售 EncounterLogic.lua:460 和 CombatLogic.lua:1424 继续消费它们。另在 reload.lua:273–277 重装时，guest_gate.lua:241 覆盖安装序号，324–326 却与第一次 StartRoom 比较；探针同一状态正确重装后 `installedBeforeStartRoom=false`。stock 计数仅在调用未安装态的包装器时增加（201–221），不能证明包装外原函数没有执行。置信度高。新启动的独立 serve 没有这个卸载遗留条件。

### F7 · major · 换房插值会重复加载已就绪的地图；旧实例也能覆盖新实例

view.lua:266–269 将本地房间不符和插值仍在旧房都转换成 follow 请求。reload.lua:193–199 在上一次异步加载完成后照常处理该请求。探针按 50ms 收到 A、A、B，在本地已是 B 时仍返回 B。另在 tick 继续增加而 inst 从 2 减至 1 时，View.snapshot 返回 true；view.lua:84–98 只比较已缓冲房间快照的 tick。无房间的加载帧也没有更新该高水位。置信度高，额外加载次数取决于到帧和加载时序。

### F8 · major · 访客把资源名格式当成资源身份，地图 id 核验失败时仍接管对象

connection.lua:98–105 和 view.lua:23–38 将协议校验过的实体、事件交给视图。messages.lua:193–199、243–253 对名字只做字符集和长度校验，名字甚至可以缺省；puppet.lua:63–69、106–108 将单位名送入 LoadPackages、SpawnUnit，228–232 将 clip 送入 SetAnimation。没有对应实体类别或动画宿主的资源目录核验。puppet.lua:77–81 在缺名字、缺 GetName、读名字出错或返回 nil 时仍认可本地 id，95–99 会 Activate；同 id 明确读出不同名字时则会避开该对象。置信度高，证据到引擎调用边界为止。

### F9 · major · 分片可跨会话合并，整帧缺少一致性与容量约束

connection.lua:27 在重连时调用 View.reset，但 view.lua:47–50 没有清除 partial。60–80 仅用 tick、parts 和 part 号归集，最后抵达的片决定整帧房间、时间、ack 和 hud；片间重复键会被静默折叠。结果可混入前一连接同 tick 的实体。messages.lua:186、281–285 给单片 1024 实体、最多 4096 片，整帧没有独立预算。另在 view.lua:112–119，ev2 按到达顺序入队，无实例检查；跨房后 302–304 仍可播放迟到事件。置信度高，未进行网络压力测试。

### F10 · major · 本席英雄位置缺失时，已接受的帧无法正常呈现

messages.lua:243–253 独立接受可选 x/y，view.lua:23–30 未补本席英雄的成对坐标要求。view.lua:238–244 将其用于 Teleport；即使跳过对齐，191–202 也会在取得本地位置后用缺失分量做减法。reload.lua:194–201 捕获绘制异常，但在该帧仍是最新快照时会重复出错。置信度高，适用于本地英雄位置读取成功的情况。

## Criteria checked

| 验收项 | 结论 | 依据 |
|---|---|---|
| 访客不推进玩法或写可保存状态 | 未满足 | F1–F5。磁盘保存和内存中进度是独立观察项。 |
| 首次安装、卸载、热更、serve 隔离 | 部分满足 | 初装序号和全新 serve 的角色判断有据；F6 证实会话状态和审计失败。 |
| 木偶隔离 | 未满足 | F5。tests/guest_view.lua:251–260 读的是桩记录的属性。 |
| 跟房不推进 run | 未满足 | F4、F7。 |
| v2 输入边界 | 未满足 | F7–F10。 |

## 攻击过但未发现独立问题的方向 / 未核验

- 正常初装已有实现者的实机顺序记录；重复 install 对未重定义目标保持同一包装器（guest_gate.lua:236）。全新 serve 的角色判断见 reload.lua:29–30、81。没有证据表明首次 StartRoom 一定漏拦，也没有确认热更期间有并发窗口。
- 门遭遇 RoomLogic.lua:789 的 StartEncounter 会被包装。已就绪且满足门条件时，767、777 在它之前标记并生成遭遇，791–796 在它之后改门。CheckRoomExitsReady（3100–3130）只是谓词。未据此推断每个锁门都能开始战斗。已解锁房间的 RestoreUnlockRoomExits 确实被路由；前置 OnAnyLoad 逻辑依然执行。
- 原版 SetupUnit 是向 ActiveEnemies 和 RequiredKillEnemies 登记的路径（RoomLogic.lua:3231–3242）。对未经 SetupUnit 的 Brawler，没有新增零售引擎层 AI、命中、死亡掉落或阻弹的证据。BlankObstacle 的伤害与碰撞也未作实机断言。未知实体类别有枚举校验，已缓冲的完整快照同 tick 或倒退 tick 会被过滤；单条 codec 消息有 64 KiB 限制。
- 未启动游戏、模拟输入、操作 GUI 或写真实存档；因此没有本轮实机哈希或平台成就观测。已有零售函数的离线反例足以否决全称承诺。
