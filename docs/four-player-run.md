# 四人在同一权威房间战斗与领取

一个 `serve` 游戏提供原版世界、角色、菜单和游戏窗口。四个独立 CLI 玩家各自向 TCP 27780 握手，从 welcome 取得稳定席号。首席控制原版英雄，其余三席控制各自绑定的 Unit。四个 CLI 可在同一台机器运行，每个只需要 texlua、LuaSocket 和到权威的 TCP 连接。游戏内操作方式仍可使用 `guest.ps1` 与本地英雄；只读订阅使用 27778，不占玩家席位。

## 准备

在仓库根目录准备全新的隔离目录。同机用回环地址，分机时使用玩家可达的权威 IPv4。

```powershell
$party = Join-Path $env:AGENT_SERVER_TMP 'h2t-party-session'
./tools/party/prepare.ps1 -SourceStage "$env:AGENT_SERVER_TMP/h2t-14aea73-guest-staff-live" -Out $party -Address 127.0.0.1 -PlayerLoader "$env:AGENT_SERVER_TMP/party-team-build/d3d12.dll" -CaptureHelper "$env:AGENT_SERVER_TMP/seat-owner/same-brawler-align/capture-secondary-scene.ps1"
```

权威机使用 Windows 零售版、Hell2Modding 1.0.125、LuaENVY 1.2.1 和支持首席 V1 `Use` 的加载器。准备器和运行器核对 DLL 哈希。启动时保持实体手柄断开，让原版识别固定虚拟通道。采集使用现有精确窗口 FFmpeg 工具。在私有 `F_Combat02` 定义中指定普通波塞冬掉落，原版遭遇生成敌群，清场后调用 `SpawnRoomReward`。每人的候选取自本席实际机会。

## 执行

同机管道操作可运行 `python "$party/operate.py" "$party"`。订阅者收到完整开场快照后写入 `room-ready.txt`，脚本再启动四个普通玩家终端，按各自席号和回传快照操作。首席从当前掉落的 `x/y` 向原版物件移动，在 `hostUseTarget=true` 时提交显式零，并在后续快照仍指向同一物件时按 Use。采集器按隔离进程 PID 和唯一的 `Hades II` 标题选择窗口。结束时使用下文的录像终端 `q` 和游戏窗口正常关闭流程。

1. 获准使用空闲 GPU 后，在权威机独立终端运行 `powershell -NoProfile -ExecutionPolicy Bypass -File "$party/host.ps1" -Run`。它启动禁存档游戏、只读快照订阅和录像终端。
2. 权威开始监听后，在四个终端分别运行各包的玩家入口。下例为第一个终端，其余将 PlayerA 改成 PlayerB、PlayerC、PlayerD。玩家也可在各自机器运行收到的包。每个终端输出的 `joined` 行给出实际席位。`status` 显示本机 `seat`、`sentSeq` 及最新权威快照，角色和领取行均带席号。四个角色都应在奖励首次生成前绑定。

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "$party/clients/PlayerA/player.ps1"
   ```

3. 每位玩家在自己的终端输入 `input <x> <y> [动作 ...]`。移动与攻击示例为 `input 0.8 0` 和 `input 0 0 Attack2`，松开为 `input 0 0`。每条是完整样本，原生租约上限 500 ms。按下和显式零分开发送，给原版采样留出时间。同一批次只会采用最新状态。`sent_input` 记录本连接已发送的序号。战斗结果核对权威同房的原版发射、弹体、OnHit、敌人 ID 和实际 HP。
4. 清场后，首席通过移动靠近原版可交互掉落，输入 `input 0 0 Use`，看到原版交互后发 `input 0 0`。原版菜单等待输入时，`status` 才显示首席可以提交的按钮。每个玩家从自己席位的 `opportunity` 和 `grantOptions` 选一个，命令形如 `boon 1/1/1 PoseidonWeaponBoon`。实际机会和选项以快照为准。普通新增访客祝福支持 PoseidonWeaponBoon 和 PoseidonSpecialBoon。宿主请求交给原版菜单协程和授予函数。客户端显示 `sent_boon` 后，再用 `status` 核对本席 `state=consumed choice=...` 和实际持有。某席错过资格、没有可授予项或请求被拒时，保留该席的实际结果。 隔离运行器使用原版选项 `/AutoAdvanceNarration=true`，有台词时由 `AutoAdvanceNarration` 等语音结束并推进普通对白。叙事分支仍由原版处理。
5. 每个玩家入口会打印自己的 `Player log` 路径，文件保留本席的发送记录和查询到的权威状态。四条权威领取回执入档后，录像终端按 **q** 完成 MP4，各玩家输入 `quit`，正常退出权威游戏。核对原视频、`stages.txt` 的发射及命中、`snapshots.tsv` 的实体及领取、`run-output.txt` 的退出码、视频哈希及存档。运行器退出码描述采集及退出。用 `./tools/publish-run.ps1 -RunDirectory $party` 发布历史文本，另交原始 MP4 和玩家记录。

## 出发与返营

首席使用原版出口，从 `Hub_Main` 到达 `Hub_PreRun` 后选择原版出发门。同一权威进程执行这次交互。普通战斗门由原版检查当前房间的退出条件，并继续使用同一份 `CurrentRun`。原版主角死亡后，原版加载营地，保留旧 `CurrentRun`。下次出发时，原版 `EndRun` 将它加入 `RunHistory`，随后 `StartNewRun` 构造新表。

权威状态中的 `night=active` 表示已确认本夜的战斗房，`night=retired` 表示已观察本夜结束。直接启动到营地时显示 `night=hub`。`night=transition` 表示换房或新夜仍在加载。`generation` 是本次权威会话中已观察的夜次序号，`roomGeneration` 是原版地图加载序号，独立的 `room=<name> id=<id>` 行与权威快照使用相同房间编号。

## 接口验证

`texlua tests/run.lua` 覆盖正式 play/serve 连接、席位代际和权威回执。`texlua tests/read_actors.lua "<游戏目录>/Content/Scripts"` 加载安装版 Lua，从原版菜单等待输入，经按钮派发、宿主授予，核对同一实际返回实例和 consumed 投影。该回放的原生交互和按钮布局为夹具。

原版 Crossroads 的离线接口可独立验证。每条命令使用独立夹具。

| 命令 | 验证内容 |
| --- | --- |
| `texlua tests/hub_party.lua room` | 正式权威读回在冲突的旧战斗房、旧 hub 表及装载代际之间识别当前 `Hub_Main`。 |
| `texlua tests/hub_party.lua seats` | 正式权威监听器与四个真实回环 TCP 客户端建立席位、读回四个不同的绑定，并将 V1 移动样本路由到各席。 |
| `texlua tests/hub_party.lua reconnect` | 同名 TCP 重连保留席位和角色，并恢复该席输入。 |
| `texlua tests/stock_hub_source.lua "<游戏目录>/Content/Scripts"` | 执行安装版 `OnAnyLoad`、`DeathAreaRoomTransition`、`SetupHeroObject` 和 hub 数据，验证带有旧战斗房的原版运行状态。 |
| `texlua tests/world_night.lua` | 通过权威接口核对准备区输入归属、跨房夜次、返营退役、新夜开启和重复或迟到回调。 |

这些回放的原生采样器、世界对象和引擎查询由夹具提供。安装版回放从 hub 加载事件开始。当前缺少可独立打开真实 `Hub_Main` 世界并调用原生四席采样器的验证入口。

## 实机结果

`49b3856` 的四个独立 CLI 在一个权威游戏的 `F_Combat02` 中共同清场。原版记录了四席的法杖发射。席 2、3、4 的弹体有敌人受击记录，席 1 的已匹配受击对象是场景可破坏物。席 1 通过自己的连接使用掉落并在原版菜单选择了 `PoseidonSpecialBoon`，另三席各自选择了 `PoseidonWeaponBoon`。权威快照 tick 733 已记录四条 `consumed`，四个角色各持有对应的 Common 祝福一层。该录像在本房领奖后结束。控制页历史条目为 `h2t-party-team-stage`。

## 席位伤害一致（seat parity）

每个席位都是原版英雄，伤害规则对谁都一样。访客席英雄是原版 `CreateNewHero` 表（`Game:EnsureGuestActor`），但不是 `CurrentRun.Hero`。原版 `CalculateDamageMultipliers`（`CombatLogic.lua:500`）用 `unit == CurrentRun.Hero` 判断“玩家”，并通过 `CurrentRun.Hero` 读特质（`HeroHasTrait`、`GetTotalHeroTraitValue`）。

**根因（2026-12-01）**：F 区敌人继承 `BaseVulnerableEnemy`，带 `IncomingDamageModifiers { Name = "BaseVulnerability", NonPlayerMultiplier = 10, Multiplicative = true }`（`EnemyData.lua:184`）。`attacker ~= CurrentRun.Hero` 时乘 10（`CombatLogic.lua:566`），所以访客法杖第一段 20 × 10 = 200。实机修复前读回（探针列 base/mult）：席 2 对 Brawler `base=20 mult=10 final=200`，Swing2 `25 × 10 = 250`；席 1 `mult=1`。反方向同源：敌人攻击者层 `PlayerMultiplier`（精英 ×2，`EnemyData.lua:338`；梦境 ×1.4–3）只认 `victim == CurrentRun.Hero`（`CombatLogic.lua:754`），`FriendMultiplier = 0`（如 `LovesickHeart` 地雷）会把对访客的伤害清零（745）。

**修复**：`src/hack/seat_scope.lua` + `Game:InstallSeatScope`（仅权威端）。攻击者或受害者是本房间绑定的访客席英雄时，原版 `CalculateDamageMultipliers` 运行期间 `CurrentRun.Hero` = 该席英雄。函数同步无 `thread`/`wait`；`pcall` 包住原函数，任何返回或报错路径都恢复主英雄；进入时若已有作用域未退出则不叠加并计 error，退出时检查 `CurrentRun.Hero` 未在函数内被改、协程未变。计数 `seatScope enter/restore/error`（探针写入 `dual-hits-state.txt`）。两侧都是英雄时受害者优先：以受害者为“玩家”的规则是受伤规则（`PlayerMultiplier`、受害者 `UseTraitValue`），保护被打的一方；攻击另一名玩家的输出特质没有原版语义。受害者是主英雄时不切换。

因此在这个函数里开始按该席自己的特质计算的类别：攻击者层 `UseTraitValue`（如 `DecayingBoostKeepsake` 的 `CurrentKeepsakeDamageBonus`）、`RequiredTrait`、`RequiredActivatedTraitName`、`ConditionalValidWeapon`、`ValidEnchantments`、`VengeanceMultiplier`、`PerUniqueGodMultiplier`、`SpentLastStandMultiplier`、`ConsecutivePercentDamage`、`ProximityThresholdExclusionBoon`，受害者层 `UseTraitValue`（受伤减免）；主英雄的这些特质不再算给访客。仍然不按席：`CalculateDamageMultipliers` 之外的一切（暴击/幸运 `CalculateCritChance`、`ActivatedDamageFloor`、`OnEnemyDamagedAction`/`CheckOnDamagedPowers`（波塞冬溅射另有 `guest_splash.lua`）、武器属性改写 `WeaponDataOverride`、法力、`DamageHero` 分支的减伤/护盾/无敌帧），以及读 run 级状态的 `ExRunDamagedThreshold`（`CurrentRun.TotalDamageTaken`）和 `NonExLowManaDamageMultiplier`（`GetHeroMaxAvailableMana()`）。

已知仍不一致（另立任务）：原版敌人 AI 只瞄准 `CurrentRun.Hero`（`EnemyAILogic.lua:5375 GetTargetId`），访客只会被流弹打到；访客受击走 `Damage` 的非英雄分支（`DamageEnemy`），没有 `DamageHero` 的无敌帧、`ConfigOptionCache.DamageTakenMultiplier`/简单模式减伤。

验证：`texlua tests/stock_seat_damage.lua "<游戏目录>/Content/Scripts" stock` 用原版脚本复现（host 20 / guest 200、精英 2/1、地雷 1/0）；不带 `stock` 时核对修复后一致、席位特质各算各的、报错路径恢复主英雄。实机用 `dual god <seat|all> lock`（测试用：HP 锁 + 原版 `CannotDieFromDamage`，不加无敌，伤害照常计算），探针 `dual-hits.tsv` 的 `hit` 行带 `base mult crit final`，`hurt` 行记录敌人打席位。

实机（2026-12-01，`dual god all lock` + `bots start --seats 1,2`，F_Combat01）：修复前席 2 每击 `mult=10`（Brawler 200/250，Guard/Mage 被一击打满），席 1 `mult=1`；修复后两席全部 `mult=1`，Swing 20/20、Swing2 25/25、Swing3 60/60，`seatScope enter=29 restore=29 error=0`。敌人打席位只采到席 1（Mage `MageRanged` 每击 base 4 mult 1 = 4）：原版 AI 不瞄准访客。曾试过测试命令让敌人用 `FireWeaponFromUnit` 向指定席开火，两次都让权威在引擎 `ScriptAction::targets` 崩溃，已撤掉；反方向一致目前只有离线证据。

## 席位伤害数字（权威窗口）

原版 `DamageEnemy`（`CombatLogic.lua:1530–1537`）把 `DisplayDamageText` 排进 `SessionMapState.PresentationQueue`，再由 `Main.lua:524` 按函数名调用。`DisplayDamageText`（`CombatPresentation.lua:1302`）按以下顺序拦截：`ShowDamageNumbers`、`ShowUIAnimations`、`SkipDamageText`、`BlockSelfDamageNumbers`、`BlockDamageNumbersByGroups`（敌人为 `{"EnemyTeam"}`，`EnemyData.lua:130`）、弹体/效果 `SkipDamageText`。

测试探针 `tools/dual/hits.lua` 在 `dual-hits.tsv` 中加两类行：
- `textq`：每次扣血后是否入队。没入队时给出原因：`SkipDamageText`、`Silent` 或 `SkipDamageTextIfNoDamage`。
- `text`：每次原版调用的结果（`shown` 或第一条拦截条件），以及攻击者 `Groups`、受害者 `BlockDamageNumbersByGroups`。

`dual-hits-state.txt` 给出按席的 `queueBy`/`textBy`。

实机（2026-12-01，F_Combat01，bots 两席）：
- run1（`dual god all lock`）：席 1 命中 20、入队 20、显示 20；席 2 命中 28、入队 28、显示 28。
- run2（只锁席 1）：席 1 15/15/15，席 2 32/32/32。
- 两席英雄的 `AttackerTable.Groups` 都为空，不被拦截。

结论：权威窗口两席都有原版伤害数字。A3 里“第二席没有数字”指的是访客窗口：访客视图当时对 ev2 `dmg` 只做闪白。现在已改为按快照 hp 下降推出数字，见 `docs/guest-view.md`“伤害数字”。

`dual hurt <席> <量>`（测试用）让权威对该席英雄调用一次原版 `Damage`，攻击者取离它最近的 `ActiveEnemies` 成员（`dual-hurt-status.txt` 记录前后 HP）。原版敌人 AI 只瞄准主英雄，这条命令用来让访客席受伤。

注意：
- `ActiveEnemies` 里也有可破坏的树。树作为攻击者时伤害为 0（实机读回 before=after）。
- `god lock` 会在同一步把 HP 抬回，快照看不到下降。这时访客的本席数字走 ev2 兜底。
