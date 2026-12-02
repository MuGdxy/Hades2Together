# 两席自动打怪（测试工具）

`tools/bots/` 让同机双实例（`docs/dual-instance.md`）的两个席位各自追踪并攻击不同的敌人，用于录制和验收。只是测试工具，不进 `src/`（D029）；输入全部走现有 CLI 输入路径，不发窗口按键、不操作 GUI（D037）。

```powershell
.\tools\h2t.ps1 dual start
.\tools\h2t.ps1 dual god all on
.\tools\h2t.ps1 dual enter F_Combat01
.\tools\h2t.ps1 bots start [--seats 1,2] [--seconds N] [--aim off|target] [--skew D] [--no-aim-gate]   # 后台运行，默认 1,2 与 120 s，最多 1200 s
.\tools\h2t.ps1 bots status    # 每席目标、距离、模式、出招次数与最近出招时刻、命中/伤害/击杀
.\tools\h2t.ps1 bots stop
```

控制页“两席自动打怪（测试工具）”面板的 开始 / 状态 / 停止 调用同一后端（`GET /api/bots`，`POST /api/bots/action?op=start&seats=1,2&seconds=N | op=stop`）。

运行目录 `%USERPROFILE%\Hades2Together\bots\`（`H2T_BOTS_DIR` 可改）：`state.json`（每 0.25 s）、`timeline-<run>.jsonl`（每 1 s 一行，最后一行是 `final`）、`bots.log`、`bots.pid`。双实例包用 `H2T_DUAL_ROOT` 指定时，bots 读同一个包。结束条件：到时、`bots stop`、或清场（见过 `room.combat = true` 之后 `combat = false` 且没有存活敌人持续 2 s，`reason = cleared`）。结束时席 1 发一次全零输入，席 2 写只有 id 的命令（原版脚本停止并释放）。

## 感知

watch 连接权威（`hello view = 2, watch = true`；dual 权威包 `allowWatch = true`，见 `docs/view-protocol.md`），按 tick 合并分片 snap2。英雄 = `c = "hero"` 且带 `s`；敌人 = `c = "unit"`、`al ~= false`、有坐标且 `hp > 0`。房间 `sync = "waiting"`（进房屏障）时不分配目标。

## 分配（`policy.assign`）

每步对在场席位枚举“每席取最近 6 个敌人之一”的全部组合，取代价最小者：

- 代价 = 各席到目标距离之和；
- 与另一席共用目标每次 +100000（只有敌人少于席位时才会共用）；
- 保持当前目标 −200（`switch_margin`，换目标要近 200 以上才划算，避免来回抖动）；
- 当前目标仍存活且持有不足 1 s（`min_hold`）时固定不换；但敌人数不少于在场席位时，两席固定在同一个敌人上的不算数（新敌人出现时立即拆开）；目标死亡或消失立即重分配。

## 行动（`policy.decide`）

- 距离 > 200：满杆朝目标走；
- 进入 200 后切到攻击模式，直到距离 > 250 才回到行走（滞回）；
- 攻击模式：摇杆 0.2 × 指向目标的单位向量（保持朝向；`fight.lua` 同样用 0.2），Attack2 按 0.2 s、松 0.2 s，每 0.4 s 一次挥杖；
- 对准门（`aim_gate`，默认开，`--no-aim-gate` 关）：到了该按下的时刻，若快照里英雄朝向（snap2 `a`，原版 `GetAngle`）与目标方向相差超过 15°（`aim_tolerance`），这一步不按，只用 0.2 摇杆转向，等待超过 0.2 s（`turn_after`）改用 0.6（`turn_scale`），对准后再按。最多等 0.5 s（`aim_wait_max`），超时照常按下并计入 `unaligned`，避免朝向读不动时卡住。已经按下的一次不因朝向变化而中断。没有朝向读数时照旧直接按；
- `retreat_hp`（默认 0，不启用）：HP 比例低于它时背向目标走。

依据（零售数据）：

- 法杖挥击 `WeaponStaffSwing/2/3` 的 `Control = "Attack2"`，`FullyAutomatic = false`（每次挥击都要重新按下），`ChargeTime` 0.06/0.11/0.36，`LockTriggerForCharge = true`（`Content/Game/Weapons/PlayerWeapons.sjson`）。按住 0.2 s 覆盖前两段的蓄力；0.2 s 也是访客 `own-input.txt` 两个读取周期，保证访客看到每个按下/松开沿。
- `ProjectileStaffSwing1/2`：`Range 430`、`Speed 4000`；第三段 `DamageRadius 240`（`Content/Game/Projectiles/PlayerProjectiles.sjson`）。430 是弹体行程，不是实际命中距离：实测（2026-12-01 第 3 次实机）席 1 在 244–266 出招大多落空，命中都发生在 150–240。所以取 200 进入、250 退出（第 4 次实机席 1 命中 3 → 8）。

## 出招方向（攻击朝向，D044）

原版英雄武器朝英雄当前朝向出招。原版配置项 `UseMouse` 为真时，原版让英雄朝**系统光标**出招（`WeaponLogic.lua`、`SpellLogic.lua`）；dual 以 `/AllowControlHotSwap=false` 启动，原版不会因虚拟手柄输入把它改成假。旧实机（下文“实机记录：出招方向”）里席 1 因此朝固定方向挥杖。

D044 起这由发行代码处理，测试工具不再切换任何配置：`src/hack/aim.lua` 在 H2T 会话的两个进程里都把 `UseMouse` 在内存中固定为假，瞄准只作为输入帧的 `aimX/aimY` 传递，权威在该席出招前按瞄准设朝向，本地预测同样处理（见[输入](input.md)“出招方向”）。bots 的选项：

- `--aim off`（默认）：手柄样本，不带瞄准。原版按摇杆转向；对准门（下）仍等朝向对准再按。
- `--aim target`：每个样本都带 `aim <角度>`，角度 = 该席英雄到目标的方向（`policy.screen_angle`）；席 1 写 `input 1 <x> <y> [Attack2] aim <角度>`，席 2 在 `own-input.txt` 段的第 5 列写角度。有瞄准时对准门关闭（朝向由瞄准直接设定，无需等待）。
- `--skew D`：攻击模式下的小摇杆从目标方向逆时针转 D°（屏幕方向），用来让移动方向故意不同于瞄准；接近模式不偏。
- `--mouse off|keep`：兼容旧命令，忽略。原来的测试特判（向权威写 `usemouse off`、结束时恢复）已删除：控制模式现在由发行代码在两个进程里设定，访客门禁也只放行这一个运行时值。

`tools/dual/aim.lua`（两端探针的 `dual_aim.lua`）只读回，不设任何配置：`dual-aim-state.txt` 每 0.5 s 写 `useMouse=…`（原版 `GetConfigOptionValue`）、`trueSteps`（读到真的步数）和发行代码的 `aimMode` 行；访客另写 `dual-ownfire.tsv`，每次本地原版开火（`WeaponsFiredRecord` 之和增加）一行 `fire <socket.gettime> <计数那一步的朝向> <本席最后看到的权威 a> <计数> <0.1 s 后的朝向>`。实测计数那一步读到的朝向可能还是这次出招转向之前的值（第 1 场：本地序列 52.6→82.7→163.1 比权威 82.7→163.1→155.7 落后一发），所以用 0.1 s 后的朝向（法杖挥击 `BlockMoveInput`，挥击期间朝向不变）。

### 出招方向统计

bots 从 watch 连接收到的每个 ev2 `proj`，若 `o` 是某席英雄，就与该席此刻目标的方向比较（`AimTally`）：`projAngle`（原版弹体 Angle）、`facing`（英雄 snap2 `a`）、`targetAngle`、`distance`、`diff`（0–180°）；带瞄准时另有 `aim`（该席最近发出的瞄准角）与 `diffAim`。访客本地开火（`dual-ownfire.tsv`）与权威上席 2 的出招配对：全局按 |Δt| 从小到大、每发至多配一次、窗口 0.6 s，`diffLocal` = 本地朝向与权威该席 `a` 的夹角（`localDt` 是本地减权威的时间差）。`aim.seats.<n>.aim`、`.local` 给出 n/中位/p90/最大，`aim.unpairedLocal` 是没配上的本地开火数，运行结束时每发的完整行以 `{"final": …}` 写进 `aim-<run>.jsonl`。逐发写进 `aim-<run>.jsonl`；`bots status` 的 `aim.seats.<n>` 给出 `fired`、`untargeted`（出招时该席没有目标）、`median`、`p90`、`max`、`within15`、`within30`、`waits`（因未对准而推迟按下的步数）、`unaligned`。角度用原版坐标：世界 y 向下，90° 指向屏幕上方（`policy.screen_angle`）。

## 输出

- **席 1**（权威本机英雄）：向权威 `commands.txt` 追加 `input 1 <x> <y> [Attack2]`（与 `h2t.ps1 input`、`fight.lua` 相同的队列）。样本变化时写，不变时每 0.5 s 重发一次。
- **席 2**（访客本席）：访客本席预测的 CLI 命令文件 `own-input.txt`（测试包 `tools/testpkg/own_input.lua`，D029）。每 0.1 s 原子替换一次（`os.replace`），内容为新 id + 一段 `x y buttons 0.35`。测试包的 `OwnInput.poll` 每 0.1 s 读一次，新 id 立即替换正在执行的脚本；同一个样本经 `Game:SubmitLocalPad` 驱动访客本地原版英雄（`padApplied` 是原生回执），并带 seq 作为输入帧发给权威。bots 停止或崩溃时，最后一段 0.35 s 后自然结束并释放。没有改 `src/`，也没有给探针加流式模式。
  - 副作用：`Own.start` 每个新 id 都调用 `resetStats`，所以 bots 运行期间 `ownSeat` 的误差统计和 `ownStarts` 只覆盖最近 0.1 s；`padSeq`/`padApplied` 不清零。

## 命中归属

ev2 `dmg` 不带攻击者，`world_view.lua` 不归本工具改。权威测试包探针（`tools/dual/authority-probe.lua` + `tools/dual/hits.lua`，复制为 `dual_hits.lua`）包装原版全局 `DamageEnemy`（`Damage` 在 `CombatLogic.lua:1420` 调用它，1516 行扣血；`world_view.lua` 包的是 `Damage`，互不干扰）。每次让 `Health` 下降的调用写一行 `dual-hits.tsv`：

```
hit <socket.gettime> <seat> <AttackerId> <victimId> <victimName> <amount> <SourceWeapon|SourceProjectile> <killed>
```

席位：攻击者是 `CurrentRun.Hero` → 席 1，是 `Game:BoundGuestUnit(席)` → 该席，否则 0（陷阱、敌人互伤等）。`AttackerId` 缺失时取 `AttackerTable.ObjectId`。`killed = 1` 表示这次把 `Health` 从正数打到 ≤ 0（之后原版 `Damage` 在 1453 行调用 `Kill`）。`dual-hits-state.txt` 给出包装状态与总数。bots 从启动时的文件末尾开始读，按席汇总命中次数、伤害、击杀和受害者名字；同时统计 ev2 `dmg` 中受害者是敌人的次数与伤害量作对照。

访客本地开火：访客测试探针在 `dual-probe-state.txt` 加了 `fired=`（只读 `CurrentRun.WeaponsFiredRecord` 各武器之和，原版 `OnWeaponFired` 处理器在 `CombatLogic.lua:3196` 计数）、`padSeq=`、`padApplied=`。`bots status` 的 `guest.firedLocal` 是 bots 启动后的增量。

## 状态字段

- `seats.<n>`：`target`/`targetName`、`distance`、`mode`（idle/approach/attack/retreat）、`presses`、`lastPressAt`（墙钟秒）、`switches`、`hits`/`damage`/`kills`/`victims`、`inputs`（席 1 为写入行数，席 2 为文件替换次数）；
- `time`：`both`（两席都有目标的秒数）、`assignedDistinct`、`attackingBoth`（两席都在攻击模式）、`attackingDistinct`（同时攻击且目标不同）；`twoPlus*` 是同样四项，但只计存活敌人 ≥ 2 的时间（只有一个敌人时两席必然共用）。`distinctAttackingFraction = attackingDistinct / attackingBoth`，`distinctAssignedFraction = assignedDistinct / both`，`twoPlusDistinctFraction`、`twoPlusAttackingDistinctFraction` 同理；
- `otherHits`（席 0）、`ev2`（dmg 对照：`amount` 是全部 dmg 之和，含对英雄的伤害；`enemyDmg/enemyAmount` 只算 bots 在快照里见过的单位键，生成后立刻被打死、没进过快照的敌人不在内，所以偏小，只作参考）、`guest`（`firedLocal`、`padSeq`、`padApplied`、`padSeqDelta`）、`room`、`reason`。

## 离线测试

`tests/test_bots.py`（分配：不同目标、敌人不足时共用、目标消失重分配、min_hold、换目标滞回；行动：满杆接近、朝向 0.2、按键节奏、攻击距离滞回、后撤；输出格式与 `Own.parseCommand` 的约束、原子替换、命中汇总与不同目标计时、分片合并）和 `tests/dual_hits.lua`（席位映射、伤害/击杀行、原返回值透传、记录出错不影响原版调用）。 D044：`tests/test_bots.py` 的 `AimTest`（瞄准格式、`dual-ownfire.tsv` 解析、按 aim 统计与全局配对、`--skew` 只偏攻击摇杆）、`tests/dual_aim.lua`（只读回、开火后 0.1 s 记朝向），发行代码见 `tests/aim.lua`。

## 实机记录（2026-12-01，F_Combat01，`dual god all on`）

`dual start` → `dual god all on` → `dual enter F_Combat01` → `bots start --seats 1,2 --seconds 150`，23.6 s 清场（`reason = cleared`）。运行文件在 `%USERPROFILE%\Hades2Together\bots\runs\20261201-193223\`（权威轨迹 `bots-live.h2tt`、bots 时间线、每 3 s 的 `bots status`、`dual-hits.tsv`、哈希）。

| 读回 | 席 1 | 席 2 |
| --- | --- | --- |
| 命中 / 伤害 / 击杀 | 8 / 255 / 1 | 13 / 995 / 12 |
| 出招次数 | 18 | 9 |

- 存活敌人 ≥ 2 时两席目标不同的时间 6.34/6.34 s（1.0），其中两席同时在攻击 0.70/0.70 s（1.0）；全程两席都有目标 11.62 s，目标不同 54.6%，同时攻击时目标不同 77.8%（只有一个敌人时必须共用）。
- ev2 `dmg` 总量 1254 = 两席命中伤害 1250 + 对英雄的 4。
- 席 2 本地：`padSeq = padApplied = 414`，本地原版开火 `fired` +9，访客 `ownProjSkipped = 9`；权威端 `AttackerId = 1000002`（访客席单位）造成 13 次伤害。
- 访客隔离：`gatePersist total=0`、`gatePlatform total=0`、`viewLocal foreign=0 subset=true`、`viewSend refused=none`；真实 Saved Games 15 个文件前后哈希一致。
- 观察：席 2（权威上的访客席单位）的挥击伤害远高于席 1（对 Brawler 首击 200，席 1 为 20/25/60），所以敌人大多被席 2 一两下打死。原因未查，不属于本工具。

## 实机记录：出招方向（2026-12-01，F_Combat01，`dual god all on`）

同一对 dual 进程连打两场：A 用旧策略（`bots start --mouse keep --no-aim-gate`，原版 `UseMouse` 不动），B 用默认（权威 `UseMouse=false` + 对准门）。两场都清场（`reason = cleared`）。结束时两个实例先走正常关闭（`CloseMainWindow`），再 `dual stop`。

| 读回 | 第 1 次 A | 第 1 次 B | 第 2 次 A | 第 2 次 B |
| --- | --- | --- | --- | --- |
| 权威 `UseMouse`（运行中） | true | false | true | false |
| 席 1 出招数，夹角中位数 / p90 | 32，98.8° / 168.8° | 21，0.0° / 0.0° | 43，141.1° / 172.9° | 20，0.0° / 0.0° |
| 席 2 出招数，夹角中位数 / p90 | 20，0.0° / 4.9° | 18，0.0° / 54.4° | 27，0.0° / 62.2° | 19，0.0° / 5.0° |
| 席 1 命中 / 按键 | 21/38 = 0.55 | 25/26 = 0.96 | 18/50 = 0.36 | 19/23 = 0.83 |
| 席 2 命中 / 按键 | 23/26 = 0.88 | 27/26 = 1.04 | 30/32 = 0.94 | 31/24 = 1.29 |
| 清场用时 | 31.5 s | 29.9 s | 37.6 s | 27.3 s |

- A 中席 1 的弹体角恒为 147.5–149.9°（`facing` 相同），与目标方向无关，复现了“首席只朝一个方向攻击”。
- 第 1 次的脚本也向访客写了 `usemouse off`：访客门禁拒绝并计数（`gatePersist SetConfigOption=2`，`gateConfig refused=UseMouse:2`）。之后改成只写权威、访客只读；第 2 次 `gatePersist total=0`、`gatePlatform total=0`、`viewLocal foreign=0 subset=true`、`viewSend refused=none`。
- 第 1 次 B 中，席 2 有 3 发在等满 0.5 s 后仍未对准（距离 66–140，朝向 1.8 s 停在 223.8°），所以加了 `turn_after`/`turn_scale`。第 2 次 B 两席都是 `waits = 0`，这一步没有被用到。
- 命中可以多于按键：一次挥杖可以打中多个敌人，第三段是范围伤害。第 2 次 B 中席 2 每发弹体平均命中 1.6 次，席 1 是 0.95 次，所以席 1 的命中/按键只有席 2 的 64%（第 1 次是 92%）。
- 真实 `Saved Games\Hades II\GlobalSettingsWin.sjson` 在两次正常关闭前后哈希相同，没有写回 `UseMouse`（bots 结束时已恢复为 true）。两个包的 profile 只多了 NVIDIA `DXCache` 文件。真实 Saved Games 的 13 个文件前后哈希一致。
- 视频：`aim-20261201-203728.mp4`（第 1 次）、`aim-20261201-204655.mp4`（第 2 次）。运行文件在 aim 任务临时目录 `live\run1`、`live\run2`。

## 实机记录：D044（2026-12-01，F_Combat01，`dual god all on`）

独立包 `H2T_DUAL_ROOT=%USERPROFILE%\Hades2Together\dual-aimfix`：`dual prepare guestview` → `dual start` → 每场 `dual reload`（首场前）/`dual reset` → `dual god all on` → `dual enter F_Combat01` → `bots start --seats 1,2 --seconds 60 …`。四场都清场（`reason = cleared`，27.7–28.4 s）。

| 读回 | (a) 手柄无 aim（第 1 场） | (a) 手柄无 aim（第 2 场） | (b) aim + 摇杆偏 90° | (b) aim + 摇杆偏 180° |
| --- | --- | --- | --- | --- |
| 席 1 与目标夹角 中位 / p90（发） | 0.0° / 0.2°（20） | 0.0° / 0.0°（22） | 0.0° / 56.8°（17） | 0.0° / 5.3°（19） |
| 席 2 与目标夹角 中位 / p90（发） | 0.0° / 6.8°（19） | 0.0° / 12.2°（15） | 0.0° / 2.4°（21） | 0.0° / 2.5°（16） |
| 席 1 / 席 2 与 aim 夹角 中位 / p90 | — | — | 0.0° / 54.7°；0.0° / 1.2° | 0.0° / 5.4°；0.0° / 0.0° |
| 访客本地与权威席 2 朝向 中位 / p90 / 最大（配对数） | 5.3° / 58.5° / 133.6°（14，旧读法） | 1.2° / 15.7° / 15.9°（15） | 0.0° / 3.5° / 9.7°（21） | 0.0° / 4.2° / 31.2°（16） |
| 两端 `UseMouse`（全程） | false / false | false / false | false / false | false / false |
| 权威 / 访客 `faced`（按 aim 设朝向的次数，累计） | 0 / 0 | 0 / 0 | 112 / 85 | 210 / 156 |

- 首席不再需要测试特判：两进程启动后第一步由发行代码设 `UseMouse=false`（`aimMode useMouseBefore=true sets=1 failures=0`），之后没有再被改回（`sets` 一直是 1）。权威 `trueSteps=0`；访客 `trueSteps=1`（探针的第一步早于第一次 `UpdateLocalPad`）。
- 第 1 场的本地朝向是在开火计数那一步读的，配对也是边收边配；改成 0.1 s 后的朝向和全局配对后（第 2–4 场），大偏差消失。第 1 场没有录像（OBS 启动时报 “not ready”，重试后录了第 2–4 场）。
- (b) 中摇杆在攻击时被换成瞄准方向（`Aim.STICK`），而两次按键之间摇杆仍偏 90°/180°，英雄在间隙里转向摇杆方向；出招仍跟随瞄准。席 1 的离群发（每场 2–3 发，与 aim 差 26–174°）都发生在距目标 628–845（bots 只在 200 内按键），即瞄准此时已指向新分配的远处目标；原因没有进一步查。
- 访客隔离：每场 `gatePersist total=0`、`gatePlatform total=0`、`viewLocal foreign=0 subset=true`；`gateConfig runtime=…UseMouse:1… refused=none`（门禁放行的就是那一次 `UseMouse=false`）。
- 设置文件：两实例走正常关闭（`CloseMainWindow`，均在 45 s 内退出），之后 `dual stop`。真实 `Saved Games\Hades II` 的 13 个文件（含 `GlobalSettingsWin.sjson`，修改时间仍是 2026-11-25）运行前后哈希一致——关闭时内存中 `UseMouse` 仍为假，没有写回。
- 视频：`aimfix-20261201-213424.mp4`（第 2–4 场）。运行文件在本任务临时目录 `live\`。

## 没解决的

- 真实键鼠玩家的光标还没换算成 `aimX/aimY`（方案见[输入](input.md)“出招方向”）；鼠标点击按引擎结构判断仍会经按键映射成为攻击（未实机确认，不点击用户鼠标），见[输入](input.md)“屏蔽鼠标”。
- 真实手柄（实体手柄）未实机验证；按原版逻辑，`UseMouse=false` 后与虚拟手柄相同。
- `ownFacing` 统计在 bots 运行中只覆盖最近 0.1 s（每个新命令 id 清零），逐发对比用 `aim.seats.2.local`。
