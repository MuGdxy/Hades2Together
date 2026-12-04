# D125 / D126 — 客机暂停代走真实物理速度驱动与「规范动作基（Canonical Action Basis）」

> 依据：D100（三阶段自洽传送与跑步动画）、D122（零 Hack 宪法）、D123（Flood-Fill + QP 散射 + A\* 寻路）、D124（统一控制权状态机）、D126（规范动作基与不变量封闭性 $\{I\}\,a\,\{I\}$ + 零魔法数配置 Schema）。

---

## 1. 背景与根因总结

在 `v0.1.1` D123 实机演示视频（`d123-scatter-lock-demo.mp4`）回看中发现三类影响「人类观感可理解性」的问题：

1. **客机暂停态权威代走零速度滑步（真实渲染缺陷）**：
   - `src/client/own_seat.lua` 原先在 `action.kind == "pause"`（`seatNav` 锁输入或剧情 `MoveHeroToRoomPosition` 权威代走）期间开启 `AddInputBlock`，靠每帧 `moveBy` → `g.Teleport` 强挪坐标，仅在启动时调一次 `SetAnimation("MelinoeRun")`；
   - 因 `Teleport` 赋予 `PlayerUnit` 零物理速度（`velocity == 0`），原版运动状态机立刻将其拉回 `MelinoeIdle`，导致**对方画面里的远程木偶正常迈腿跑，而本机自己的英雄直立平移滑步**。
2. **寻路散开后停在散射行进面向**：
   - `SeatNavResolveOverlap` / `SeatNavMove` 到位后未恢复散射前的原始面向（或未朝向目标门），角色容易面朝墙壁或背对房间。
3. **旧脚本与局部裸传送不符合「人类可看懂」边界**：
   - `src/hack/flashback.lua:176` `FlashbackEnd` 与 `tools/testpkg/npc.lua:187` `TestNpcBring` 仍在调用裸 `g.Teleport`（无 `TeleportAction.run` 三段式消失/现身特效与音效）；
   - `tools/trio/live-seatnav-scatter.ps1` 中：
     - 解锁后对 Guest2 发出的 `0,-1` 输入将其直接顶向 `F_Opening01` 顶部斜拱门墙沿墙斜滑；
     - 录屏镜头内触发了 B 类布景命令（Scene 2 的 `reset`、`kill-all`、`seatnav spawnoverlap`、`seatnav gather ... 420` 预传送），让不知情观众看到无上下文的瞬移与秒杀。

---

## 2. 客机暂停态真实物理速度驱动与面向恢复（D122 通用机制）

### 2.1 `src/client/own_seat.lua` + `src/client/play.lua` + `src/client/local_seat.lua`
- **保留引擎级输入封锁**：暂停态继续维持 `AddInputBlock({ Name = "H2TOwnSeat" })`（或 `cutsceneBarrier` 的 `combat` 封锁模式），100% 屏蔽人类本地键鼠与物理手柄；同时 `Play:ownSent` 在 `own.blocked == true` 时停止向 `Game:SubmitLocalPad` 提交脚本/本地样本（仅在进入暂停前若曾粘滞非零摇杆时释放一次中性帧并清空 `padEdges.queue`），而上行网络包仍照常发往权威以验证 `SeatInputBlock` 的 `neutralInputs` 拦截计数。
- **真实物理速度驱动（零 `Teleport` 滑步、零 `SetAnimation` 假动画）**：
  - 纯决策函数 `Own.pauseDrive(own, x, y, action, localPres)` 严格区分四种状态：
    1. **`snap`**：当 `action.reason == "down"` 或 `action.tpChanged == true`（权威显式触发了带特效的 `TeleportAction`）或 `dist > own.threshold` 时，先 `g.Stop` 再直接 `g.Teleport` 对齐，绝不走穿墙；
    2. **`local_pres`**：当 `RoomIntro` 或 `CutscenePlay` 正在本地演播过场时礼让控制权；
    3. **`move`**：当 `dist > Own.PAUSE_DEADZONE`（`10 px`，与 `Puppet.HERO_MOVE_DEADZONE` 对齐）时，维护房间级单实例可复用 `H2TView = true` 的 `InvisibleTarget` 锚点并调用原版引擎 `g.Move({ Id = heroId, DestinationId = marker, SuccessDistance = 6, ContinueToGoal = authMoved })`，由引擎赋予本地 `PlayerUnit` 真实物理速度，自然触发原版 `MelinoeRun` 步态、脚下扬尘与平滑转向，与远程 `nativeHero` 木偶 100% 视觉一致；
    4. **`stop`**：当权威停步且 `dist <= Own.PAUSE_DEADZONE`（或超过 `PAUSE_SETTLE_GRACE = 0.08 s` 无新位移）时立即调用 `g.Stop({ Id = heroId })` 自然刹停进入 `MelinoeIdle`，再对齐权威最终面向 `authA`。
  - **解锁与切房清理**：离开 `pause` 时必调用 `g.Stop`、销毁 `own.pauseMarker` 并移除 `AddInputBlock`；切房时自动丢弃旧房锚点引用，零泄漏。
- **`Game:SubmitLocalPad` 升格进发行代码**：移入 `src/client/local_seat.lua`，解除对 `tools/testpkg/` 的依赖。

### 2.2 `src/authority/nav_scatter.lua` + `src/hack/seat_nav.lua` — 朝向纳入散射优化目标与「边走边转身」进近曲线

为彻底杜绝「先背对房间停下，再原地僵硬转体」的机械感，D125 将目标朝向单位向量 $\hat{d} = (\cos\theta_0, -\sin\theta_0)$（Hades II 世界坐标系）直接纳入两层纯数学优化模型：

1. **散射终点前向扇角凸二阶锥惩罚（`NavScatter.solveScatter`）**：
   - 可调参数（均暴露于 `src/config.lua`、`NavScatter` 常量及 `opts` 覆盖，拒绝硬编码魔法数）：
     - `scatterConeDeg = 160`（前向散射总扇角，默认半角 `±80°`，$\cos 80^\circ \approx 0.17365$；可经 `config.scatterConeDeg` 或 `opts.coneAngleDeg` / `opts.coneHalfAngleDeg` 覆盖）；
     - `scatterHeadingJitterDeg = 20`（旋转不变的每席最终目标朝向随机化幅度 `±20°`，$\theta_i^* = (\theta_0 + \Delta\theta_i) \bmod 360^\circ$，$\Delta\theta_i \in [-20^\circ, +20^\circ]$；按 `(mapLoad, anchorQuantized, seatId)` 确定性哈希生成，兼顾实战自然微差（杜绝克隆人式机械对齐）与单测 100% 可复现；可经 `config.scatterHeadingJitterDeg` 或 `opts.headingJitterDeg` 覆盖，设为 `0` 关闭随机化）。
   - 在可行域 $\Omega_{\text{walk}}$ 上向二次能量目标追加 $C^1$ 凸二阶锥铰链惩罚项：
     $$E_{\text{cone}}(\mathbf{p}_i) = w_{\text{cone}} \max\!\Big(0,\; \cos(\theta_{\text{half}})\|\mathbf{p}_i - \mathbf{x}_0\| - (\mathbf{p}_i - \mathbf{x}_0)\cdot \hat{d}\Big)^2$$
   - **关键性质**：
     - 落入前向扇角内时惩罚严格为 `0`（零额外偏置）；
     - 落到背后方向（夹角 $> \theta_{\text{half}}$）时受到平滑凸二次惩罚，自动在 Phase 1 贪心播种、Phase 2 投影 Gauss-Seidel（精确梯度 $\nabla E_{\text{cone}}$ 与 Gauss-Newton 曲率）与 Phase 3 Lloyd 细化中被拉回前向扇形编队；
     - 若前方紧贴死墙无可行格，硬约束 $\mathbf{p}_i \in \Omega_{\text{walk}}$ 自动占优并优雅退化至侧后方可行格，零 `NaN`、零穿墙、零特判；
     - L3 散射缓存键同步编码量化朝向与扇角参数，杜绝不同朝向误命中。
2. **末段「边走边转身」切线进近原语（`NavScatter.computeApproachVelocity`）**：
   - 在 `SeatNavMove` 最后 `~64–110 px` 进近段（`approachDist = 110`），以平滑偶极子圆弧切线速度场（Dipole Circular-Arc Tangent Field）驱动最后一段走位，目标切线直接对准该席位经旋转不变随机化后的最终朝向 $\theta_i^* = \theta_0 + \Delta\theta_i$：
     - 当进入前向漏斗（$a = \hat{u}\cdot\hat{d}_i > 0.15$）时，沿超线性收敛偶极子圆弧切线场 $\mathbf{v}_{\text{arc}} \propto 1.65(\hat{u}\cdot\hat{d}_i)\hat{u} - \hat{d}_i$ 滑入终点（满足 $\mathbf{v}_{\text{arc}}\cdot\hat{u} = 0.65 a > 0$ 严格收缩且角差按 $\phi \propto d^{1.54}$ 快速归零）；
     - 当从侧后方/180° 反向切入（$a \le 0.15$）时，平滑绕经终点侧后方无障碍过渡点 $\mathbf{q} = \mathbf{p}^* - L\hat{d}_i \pm L\hat{d}_{i\perp}$ 再自然接入前向圆弧漏斗，避免直接冲过终点或原地折返；
   - $90^\circ/135^\circ/180^\circ$ 切入均在到达半径内将真实跑动速度矢量自然摆正至目标朝向，停步瞬间即自然面向前方进入 `MelinoeIdle`；
   - 每步均通过 `domain`（格点 + Supercover DDA）核验前瞻点无碰撞，窄廊中 $k$ 自动回退（$k \to 0.5k \to 0.25k \to 0$），绝不弯撞墙壁；
   - **极端窄地形兜底**：仅当 1 格死角等极端地形迫使无法弧线切入、到达后残余角差仍 $> 25^\circ$（`residualTurnTol = 25`）时，才在释放 `seatNav` 锁前执行一次极短的 `SetAngle(Duration = 0.12)` 微调并短暂同步 `authA` 至客机。
   - **调用方约定**：`SeatNavResolveOverlap` 默认自动传入锚点原始面向 `desiredAngle = sharedOrigAngle`；`GatherAtDoor` 传入 `faceTargetId = door.ObjectId` 使小队到位面向出口门；`SeatWorldMove` 尊重原版 `args.Angle` / `args.AngleTowardId`。

---

## 3. 规范动作基（Canonical Action Basis）、Hoare 不变量封闭定理与 $O(m)$ 正交验证

> **命名统一（D126）**：全文统一使用 **「规范动作基（Canonical Action Basis）」** 指代面向玩家与演示镜头的正交原子动作集合 $\mathcal{A}$，不再使用容易与网络架构「权威端（Authority）」混淆的“权威 CLI”或零散“白名单 CLI”称谓。

### 3.1 Hoare 不变量封闭定理 $\{I\}\,a\,\{I\}$ 与 $O(m)$ 正交验证法

令 $I$ 表示全局可观测系统健康不变量（由 6 项机器可执行断言组成，见 `tools/testpkg/canonical_invariant.lua` 的 `CanonicalInvariant.check`），令 $\mathcal{A} = \{a_1, a_2, \dots, a_m\}$ 为规范动作基。若每个原子动作 $a_i \in \mathcal{A}$ 均满足 Hoare 三元组：

$$\{I\}\; a_i \;\{I\} \qquad (\forall i \in \{1, \dots, m\})$$

则由归纳法，任意长度 $k$ 的串行动作组合 $a_{i_k} \circ \dots \circ a_{i_2} \circ a_{i_1}$ 自动满足：

$$\{I\}\; a_{i_k} \circ \dots \circ a_{i_1} \;\{I\}$$

- **将回归验证复杂度从 $O(m^k)$ 组合爆炸降回 $O(m)$**：只需独立验证每个原子基动作 $a_i$ 守住 $\{I\}\,a_i\,\{I\}$，即可保证任意组合（例如 `seatnav overlap` $\circ$ 自由 `input` 跑图 $\circ$ `seatnav gather`）无缝交接；
- **零补丁根因定位**：一旦任意组合出现异常（例如接管散开后交还控制权发生卡死、滑步或位置跳变），立即调用 `CanonicalInvariant.check(snapshot)` 精准定位首个破坏 $I$ 的原子动作与违例规则，从根源修复而非在组合间堆砌补丁。

### 3.2 机器可执行的六项全局不变量 $I$（`CanonicalInvariant.check`）

| 规则名 | 强制断言内容 | 默认阈值 |
| --- | --- | --- |
| **`locks_clean`** | `seatInputBlock == "none"`、`seatNav locks == "none(0)"`，所有在线客机 `inputControl.locked == false` 且 `IsInputAllowed ~= false` | 零残留锁 |
| **`phasing_clean`** | 所有存活在线英雄无残留 `PhasingFlags["H2TSeatNav"]`（倒地/掉线席位允许 `H2TInert`） | 零残留穿人 |
| **`sync_bounded`** | 所有在线客机终态满足 $\|\mathbf{x}_{\text{local}} - \mathbf{x}_{\text{auth}}\| \le \varepsilon_{\text{pos}}$ 且 $|\angle_{\text{local}} - \angle_{\text{auth}}| \le \varepsilon_{\text{angle}}$ | `posEps = max(ownDeadband * 2, 12) px`，`angleEps = 15°` |
| **`rest_stable`** | 静止采样间隔 $\ge 0.5\text{ s}$ 时 `postStillDrift <= driftEps`，且客机 `pauseMoving ~= true` | `driftEps = 2.0 px` |
| **`context_clean`** | 权威端 `seatContext` 严格满足 `leak == 0` 且 `foreignWrite == 0` | 零上下文泄漏 |
| **`save_isolated`** | 若提供 `savedGames` 校验结果，严格满足 `equal == true` 且 `diffCount == 0` | 零真实存档写入 |

### 3.3 「人类可看懂」五维观感约束

除上述 6 项机器不变量 $I$ 外，任何出现在**面向人类演示镜头（Showcase / Live Recording）**或**玩家可见运行态**的规范基动作，必须同时满足以下**五维观感自洽约束**：

| 维度 | 强制不变量 |
| --- | --- |
| **1. 动画（Animation）** | 动作与姿态由真实状态机/物理速度自然驱动（跑步必出 `MelinoeRun`、静止必回 `MelinoeIdle`），严禁直立平移或无动画滑步 |
| **2. 物理速度（Velocity）** | 位移必须由物理摇杆或引擎 `Move()` 产生真实速度沿无障碍路径行进；禁止用逐帧 `Teleport` 假装走路，禁止让角色无意义顶斜墙摩擦 |
| **3. 视听特效（VFX / SFX）** | 任何非物理连续位移（显式传送/超时兜底/闪回回归）**必须**经 `TeleportAction.run` 播放三阶段特效（起点 `TeleportDisappear` + `/SFX/Menu Sounds/ChaosRoomEnterExit` → `Teleport` 标 `tp` 零插值 → 终点 `ThanatosTeleport`） |
| **4. 面向（Facing）** | 移动时朝向真实速度方向，攻击时朝向瞄准向量，系统接管走位/散射到位后在解锁前转回原始面向或目标朝向（如门口） |
| **5. 输入锁状态（Input Lock）** | 系统接管期间必须进入统一 `SeatInputBlock`（如 `seatNav` / `talk` / `cutsceneBarrier`），屏蔽玩家输入并上报 `inputControl`，结束时 100% 清理交还控制权 |

代码层声明式注册表位于 [`tools/testpkg/legible_actions.lua`](../../tools/testpkg/legible_actions.lua)，机器不变量检查器位于 [`tools/testpkg/canonical_invariant.lua`](../../tools/testpkg/canonical_invariant.lua)（均挂载于 `tools/testpkg/init.lua`，并在控制台暴露 `seatnav actions` 与 `seatnav invariant`）。

### A 类：规范动作基 $\mathcal{A}$（`legible`, `basis = true`, $\{I\}\,a\,\{I\}$ — 允许出现在演示镜头内）

| 命令 / 操作 | 动画 | 物理速度 | VFX / SFX | 面向 | 输入锁 |
| --- | --- | --- | --- | --- | --- |
| `input` / `trio input`（开放通畅路径） | 原版 `MelinoeRun` / 武器 / 冲刺 | 真实手柄摇杆物理速度，沿无遮挡路线移动 | 脚步尘、武器拖尾、冲刺特效 | 跟随摇杆或显式 `aim` | 解锁态（`none`） |
| `use` / `trio use` | 原版交互/拾取演出 | 静止或原版入场走位 | 交互光效与音效 | 朝向目标 | 交互演出期间按原版锁 |
| `reward take` / `reward choose` / `boon` | 祝福菜单开合与神明光柱 | 选祝福期间静止 | 神祇光柱与选定音效 | 朝向奖励 | 按席菜单锁，选完释放 |
| `exit start` / `exit confirm` / `exit cancel` | 投票提示 + 集结跑动 + 过门 | `GatherAtDoor` 走 `SeatNavMove` 真实跑动 | 门体光效；远距兜底必走 `TeleportAction.run` | 到门前面向出口门 | 集结期 `seatNav` 锁 → 切房锁 |
| `talk use` / `talk advance` / `talk vote` | 原版对话立绘与气泡 | 对话期间静止 | 语音/字幕/投票音效 | 朝向 NPC | `talk` 锁，结束释放 |
| `cutscene skip` / `cutscene done` | 原版播片/跳过条 | 播片期间静止 | 原版过场视听 | 原版演出决定 | `cutsceneBarrier`（保留跳过 UI）→ 全员完成释放 |
| `runclear close` | 关闭结算屏 | 静止 | UI 关闭音效 | 保持 | 菜单锁释放 |
| `buy start` / `buy confirm` / `buy cancel` | 合资购买提示与坩埚演出 | 静止 | 原版解锁特效/音效 | 朝向交互点 | 投票/菜单锁 |
| `gift` | 赠礼演出 | 静止 | 礼物图标与好感音效 | 朝向 NPC | `talk` / 演出锁 |
| `appearance` | D120 换装/描边/脚底环 | 保持 | `GrannyTexture` 贴图 + 席位环 | 保持 | 解锁态 |
| `seatnav overlap` | 双端真实物理跑散（零滑步） | 权威闭环 A\* + 客机 `Move/Stop` | 脚步尘 + 临时 `H2TSeatNav` 穿人；兜底走 `TeleportAction` | 行进跟速度，到位锁内转回原始面向 | `seatNav` 锁 → 到位转向后释放 |
| `seatnav gather [timeout]`（**仅 `approachDist=0`**） | 真实物理 A\* 集结跑动 | 权威闭环 A\* + 客机 `Move/Stop` | 脚步尘；远距兜底走 `TeleportAction.run` | 到位锁内转向出口门 | `seatNav` 锁 → 到位转向后释放 |

### B 类：仅限离线 / 录屏前布景的调试原语（`staging_only` — 严禁在演示镜头内触发）

| 命令 / 原语 | 归类原因 | 正确用法 |
| --- | --- | --- |
| `seatnav spawnoverlap` | 强制将全部席位静默/瞬移叠到同一出生点（0px 重叠） | 仅在 `record start` **之前**布景 |
| `seatnav stage-gather [dist]` / `seatnav gather <to> <dist>0` | 瞬移全员到距出口门指定距离处 | 拆分为录屏前 `seatnav stage-gather` + 镜头内纯 `seatnav gather` |
| `teleport` / `npc bring` | 任意坐标/NPC 旁瞬移（虽已统一走 `TeleportAction.run`） | 仅用于测试前态布景（除专门演示 D100 传送机制本身外） |
| `env kill-all` / `env keep-one` / `env cage` / `env wheel` | 瞬间清怪/强开笼/强转舵 | 仅在录屏前或离线验收准备前态 |
| `reset` / `enter` / `state` / `boss` / `runclear open` / `story initiator` | 硬切房、注入存档状态、跳 Boss 阶段 | 仅用于测试前态与检查点切换 |
| `god` / `godkeep` / `weapon` / `trait` / `wallet set` / `burn` / `mana` / `rerolls` | 无敌、强行改武器/祝福/数值 | 仅测试前态配置，绝不代表玩家能力 |
| `npc spawn` / `npc queue` / `npc play` / `mainline` | 强刷 NPC 或覆盖对话资格 | 仅对话/剧情测试前态 |
| `seatfield` / `seatblock` / `fault` / `effect` / `perseat` / `cutscene start` / `presdemo` / `serialtrace` / `aggro force` / `player add/remove` | 内部状态/故障/合成事件探针 | 仅专项回归测试与诊断 |

### R 类：只读诊断命令（`readback` — 零世界副作用，任何时候安全）

`help`, `status`, `players`, `player list`, `config`, `reward list`, `exit status`, `runclear status`, `cutscene status`, `talk status`, `seatctx status`, `seatctx integrity`, `use list`, `aggro status`, `scale status`, `wallet`, `buy status`, `gift status`, `h2tsave status`, `h2tsave digests`, `appearance status`, `npc list`, `seatnav status`, `seatnav actions`, `seatnav invariant`, `bossmp status`。

---

## 4. 全仓旧脚本与裸传送盘点审计清单

### 4.1 `src/hack/*.lua` 位移与传送点全量审计

| 文件与位置 | 原实现 | 审计结论与修复状态 |
| --- | --- | --- |
| `src/client/own_seat.lua:538-554` | 暂停态用 `moveBy(Teleport)` 滑移 + 单次 `SetAnimation("MelinoeRun")` | **已根治（D125）**：改用引擎真实物理 `Move/Stop` + 可复用 `H2TView` 锚点，彻底消除零速度滑步 |
| `src/hack/flashback.lua:176` `FlashbackEnd` | 裸 `pcall(g.Teleport, ...)` 回归观战席位，无特效无音效 | **已修复（D125）**：改为 `TeleportAction.run(g, item.hero.ObjectId, ...)` 三段式传送特效 + 音效 |
| `src/hack/seat_bind.lua:295` `AlignSeatsToRoomEntrance` | 已使用 `TeleportAction.run` + `SeatNavScatter` | **合规**（已满足三段式传送与连通散射） |
| `src/hack/exit_door.lua:230-241` `GatherAtDoor` | 已优先 `SeatNavMove`，回退 `TeleportAction.run` | **已增强（D125）**：补齐 `faceTargetId = door.ObjectId`，到位/回退均面向出口门 |
| `src/hack/seat_nav.lua:710, 1026` | 兜底/显式传送已使用 `TeleportAction.run` | **已增强（D125）**：补齐到达后锁内平滑恢复原始/目标面向 |
| `src/hack/seat_world.lua:295` `SeatWorldTeleport` | 扇出原版 `nextFn(own)`（由 `WorldView` 包装标 `tp`） | **合规（原版表现扇出）**：原版调用方自带 Boss 换阶段/入场渐变表现，扇出不额外叠重复特效 |
| `src/hack/guest_gate.lua:318` | 进房未渲染前把本地英雄放至 `HeroStartPoint` | **合规（不可见初始化阶段）**：与 `TeleportAction` `silent` 语义一致 |
| `src/hack/puppet.lua:410, 760, 793` | 远程 `nativeHero` 木偶仅在初始出生 / `stepped`（权威 `tp` 跳变）/ 超 `HERO_SNAP_DIST=180px` 时 `Teleport`，常规行走全走 `h2t_guest_submit` 真实速度 | **合规**（已满足无滑步规范） |

### 4.2 `tools/testpkg/*.lua` 与 `tools/trio/*.ps1` / `tools/milestone/*.ps1` 脚本审计

| 脚本与位置 | 发现问题 | 修复与处理状态 |
| --- | --- | --- |
| `tools/testpkg/npc.lua:187` `TestNpcBring` | 调用裸 `g.Teleport` 且无特效 | **已修复（D125）**：改为 `TeleportAction.run` 并在 `legible_actions.lua` 标记为 `staging_only` |
| `tools/testpkg/seatnav.lua:126-141` `seatnav gather` | `approachDist > 0` 在同一命令里混合了预传送布景与镜头内走位 | **已修复（D125）**：拆分显式 `staging_only` 命令 `seatnav stage-gather [dist]`，并对 `gather` 传 `approachDist > 0` 标为 `staging_only` |
| `tools/trio/live-seatnav-scatter.ps1:258` | 解锁后对 Guest2 发 `0,-1` 直撞 `F_Opening01` 顶部斜拱门墙沿墙斜滑 | **已修复（D125）**：改为沿 `F_Opening01` 中央开阔走廊向东南方通畅区域折线跑动，零顶墙斜滑 |
| `tools/trio/live-seatnav-scatter.ps1:269-290` | OBS 录屏中途执行 Scene 2 的 `reset`、`kill-all`、`spawnoverlap`、`gather 5.5 420`（均为 B 类布景命令） | **已修复（D125）**：录屏镜头内严格仅执行 A 类操作（Scene 1 完整展示叠点 → 锁输入真实跑散 → 到位转回原始面向 → 解锁 → 通畅自由跑）；Scene 2 `F_Combat01` 移至停录后继续跑完整实机遥测校验 |
| `tools/trio/live-bossmp.ps1`, `live-dialog.ps1`, `live-p5.ps1`, `live-d101-vis-cam.ps1`, `tools/milestone/live-*.ps1` | 各类功能验收脚本使用 `teleport` / `reset` / `kill-all` / `god` 搭建前态（遵循 D035 测试规范） | **已归类备案**：均属测试前态布景脚本，面向人类发布演示录屏时须遵守本规范仅在录前执行 B 类布景 |
