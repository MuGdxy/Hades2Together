# 独立开发场景

在仓库根目录运行 PowerShell。准备命令需要 Windows 零售版 Hades II、[四席输入加载器](four-player-run.md)及其 `Hell2Modding-GLOBAL` 和 `LuaENVY-ENVY` 插件目录。现有原生适配器面向 Steam v1.143476。普通玩家 CLI 还需要 PATH 中的 `texlua.exe` 和 LuaSocket。

```powershell
$game = 'C:\Program Files (x86)\Steam\steamapps\common\Hades II'
$common = @{
    GameRoot = $game
    PlayerLoader = 'C:\dev\party-loader\d3d12.dll'
    LoaderPlugins = 'C:\dev\party-loader\ReturnOfModding\plugins'
}
$scratch = 'C:\dev\h2t-stages'  # 本机已有的实体目录
$hub = .\tools\prepare-stage.ps1 Hub_Main @common -Out "$scratch\hub"
$moros = .\tools\prepare-stage.ps1 QuestUnlockMoros @common -Out "$scratch\moros"
$unmet = .\tools\prepare-stage.ps1 QuestUnlockMoros @common -Out "$scratch\moros-unmet" -MorosState Unmet
$dora = .\tools\prepare-stage.ps1 DoraGift @common -Out "$scratch\dora"
$doraPoor = .\tools\prepare-stage.ps1 DoraGift @common -Out "$scratch\dora-poor" -DoraState Unaffordable
$doraUnmet = .\tools\prepare-stage.ps1 DoraGift @common -Out "$scratch\dora-unmet" -DoraState Ineligible
$seeded = .\tools\prepare-stage.ps1 MysteryGarden @common -Out "$scratch\garden-seeded"
$harvestable = .\tools\prepare-stage.ps1 MysteryGarden @common -Out "$scratch\garden-harvestable" -GardenState Harvestable
$combat = .\tools\prepare-stage.ps1 F_Combat01 @common -Out "$scratch\combat"
$door = .\tools\prepare-stage.ps1 F_Combat01 @common -Out "$scratch\door" -CombatState DoorReady
$boon = .\tools\prepare-stage.ps1 F_Combat01 @common -Out "$scratch\boon" -CombatState BoonReady
$campaign = .\tools\prepare-stage.ps1 Campaign @common -Out "$scratch\campaign"
$guardian = .\tools\prepare-stage.ps1 Guardian @common -Out "$scratch\hecate" -Guardian Hecate
```

每次准备都创建独立目录。返回对象包含 `Stage`、`MorosState`、`GardenState`、`CombatState`、`State=staged`、`Scene=native-authority-package`、`Root`、`Endpoint` 和 `StageCommand`。`stage-name.txt`、`moros-state.txt`、`garden-state.txt` 和 `combat-state.txt` 标识目录。保留 `Root`，后续启动、玩家连接和控制命令都指向这个目录。准备完成时游戏仍关闭。

| 场景 | 权威启动时创建的状态 | `state=ready` 所需读回 |
| --- | --- | --- |
| `Hub_Main` | 使用原版房间及英雄挂接，以空的四席网络会话启动。 | 确认当前 hub 实例，以及四个已连接、存活、绑定不同原生角色且可提交输入的席位。 |
| `QuestUnlockMoros -MorosState Ready`（默认） | 使用原版 Crossroads。独立进度提供命运清单与 Moros 首次相遇记录。 | 确认 hub 实例、命运清单物件、原版解锁与完成资格、`Complete` 状态和三个零余额。 |
| `QuestUnlockMoros -MorosState Unmet` | 独立进度提供命运清单，首次相遇条件保留为空。 | 确认 hub 实例、命运清单物件、`Unlocked` 状态、完成资格为 false 和三个零余额。此时 `questReady=false`。 |
| `DoraGift -DoraState Affordable\|Unaffordable\|Ineligible` | 原版朵拉、送礼前置条件和访客初始花蜜。 | `giftFixture.ready` 确认原版朵拉和礼物对象；每席的 `hubProximity` 与钱包随连接更新。 |
| `MysteryGarden -GardenState Seeded`（默认） | 原版花圃 `583640` 已播种，背包里还有两颗谜之种子。其余花圃可用于原版播种。 | `gardenReady` 确认初始化的原生花圃可读。`gardenCaptured` 单独表示场景作物已保存四席抽取结果。 |
| `MysteryGarden -GardenState Harvestable` | 同一花圃直接可收获。 | 同上。四席接入后可直接收获，无需推进成长。 |
| `F_Combat01 -CombatState Combat`（默认） | 禁用存档，以原版战斗房直接启动。 | 确认当前战斗房实例及英雄。四席是否已绑定单独由 `partyReady` 报告。 |
| `F_Combat01 -CombatState DoorReady` | 在原版战斗房布置空遭遇和无默认奖励的初始状态。 | 原版检查允许离场且至少一扇普通原生门可供单独准备。 |
| `F_Combat01 -CombatState BoonReady` | 在原版战斗房布置空遭遇和无默认奖励的初始状态。 | 确认原生房间可接收独立生成的祝福，当前敌人未阻挡祝福交互。 |

## 为差异测试准备原版前置

已配置日常场景 CLI 时，可直接准备一档以下的计数。此处省略变体，沿用 `QuestUnlockMoros` 的默认 `Ready`：

```powershell
.\tools\h2t.ps1 stage prepare moros-n-minus-one QuestUnlockMoros -Prerequisite @('uses:NPC_Dora_01=3')
.\tools\h2t.ps1 stage status moros-n-minus-one
```

用现有场景和新的输出目录。下面保留 Moros 场景原来的领取流程，另外配置三项前置。把朵拉的原版使用计数设为 3，供需要以 4 为阈值的测试使用，例如 `DoraAboutShades01` 的其中一个条件。其他对白资格由原版游戏检查。

```powershell
$case = .\tools\prepare-stage.ps1 QuestUnlockMoros @common -Out "$scratch\moros-prerequisites" -MorosState Ready `
    -Prerequisite @('resource:MetaCurrency=100', 'uses:NPC_Dora_01=3', 'dialogue:DoraFirstMeeting')
$case.Prerequisites
& $case.StageCommand start
& $case.StageCommand status
```

支持 `resource:ID=COUNT`（持久材料余额）、`uses:ID=COUNT`（原版使用次数）、`enemy-kills:ID=COUNT`（同类敌人累计击杀）、`npc-conversations:ID=COUNT`（NPC 累计对话）和 `dialogue:ID`（开局前已看过的对白）。计数可为 0，表示恢复为原版的空记录。零售版标识在场景冷启动时校验。材料准备同时保证累计获得量能支撑起始余额。该选项用于禁存档的独立场景，原始 `Campaign` 起点不接受这些设置。

`$case.Prerequisites` 是准备请求。启动后，`status` 的 `stagePrerequisite` 行记录原版字段的初始读回 `seeded` 和当下读回 `current`。材料行另外报告当前局真实取得与消耗 `runGained/runSpent`，其余行以 `run` 显示此局的记录。用游戏里的原版使用动作触发下一档，然后再次读 `status`。在上例中，原版命运清单的奖励需另行按领取，观察 `quest=QuestUnlockMoros` 变为 `CashedOut`、主位花蜜从 0 变为 1。测试预设不会调用原版领取或补写其回执。

`world-upgrade:WorldUpgradeStormStop` 可为独立场景准备已解锁的止风咒。这个选项接受安装版 `WorldUpgradeData` 中的升级 ID，通过原 `UnlockWorldUpgrade` 设置初始解锁。状态中的 `seeded`、`current`、`owned` 与 `run` 分别记录初始解锁、当前记录、当前持有及本局新增。

若只想离线核对计数和读回，在准备上述包之后运行 `texlua tests/stage_prerequisites.lua "$game\Content\Scripts" $case.Root`。用例执行安装版的计数、资格判定与领取函数，检查准备值 3 与一次原版计数后的 4。

### 釜中四项原版结算的离线复验

配置本页的场景 CLI 环境变量后，在仓库根目录为每项选择新的独立包 ID。以下命令先用公开的 `stage prepare … Hub_Main -Prerequisite` 准备原版材料和对白，再对该包执行安装版 Lua。

```powershell
.\tests\campaign_milestone_cauldron.ps1 -Milestone surface_cured -Id cauldron-cure -Prepare
.\tests\campaign_milestone_cauldron.ps1 -Milestone surface_cured -Id cauldron-cure
```

其余可选项为 `surface_open`（开地表）、`storm_stop`（止风）和 `time_stop`（止时）。首次准备按当前安装版配方留两次用量。复用同一包时省略 `-Prepare`。输出逐项记录缺料拒绝、原版升级和材料结算，并核对余额仍够时重开已购菜单也只结算一次。解咒还检查原版开场的诅咒资格，止时检查原版解除营地出口叙事阻挡的回调。

证据层是 `installed-script`。Lua 运行原版菜单输入派发、资格判定、购买、扣费和升级逻辑。屏幕输入事件、引擎画面和音频由离线夹具提供。这条命令无需启动 Hades II 或连接玩家。

## 启动和操作

选一个目录启动，Steam 同一时间运行一个权威进程。开始前断开实体手柄，让原版识别加载器的虚拟通道。首次运行加载器时，如有其引导窗，按加载器流程完成即可。

```powershell
$stage = $hub  # 或 $moros、$unmet、$seeded、$harvestable、$combat、$door、$boon
& $stage.StageCommand start
& $stage.StageCommand status
```

`start` 返回 `state=starting`、PID 和 `127.0.0.1:27780`。在四个终端各运行一个普通玩家，各自用已有的 `status`、`input` 和 `quit` 命令继续操作。随后再次运行场景 `status` 读取权威结果。

```powershell
& "$scratch\hub\players\A\player.ps1"
& "$scratch\hub\players\B\player.ps1"
& "$scratch\hub\players\C\player.ps1"
& "$scratch\hub\players\D\player.ps1"
```

以上路径中的 `hub` 换成选定的场景目录即可。基础监听器按连接先后占用空位。同名重连使用已保留的席位。带场景席位映射的监听器还可固定 PlayerA–D 到席位 1–4。

本地控制命令使用同一权威进程的文件队列。在另一个 PowerShell 进程中将 `$env:USERPROFILE` 指向 `<Root>\profile`，再运行仓库的 `tools/h2t.ps1`。现有 `tools/h2t.ps1 enter F_Combat01` 继续用于已启动的兼容战斗开发进程，见[本地 CLI](cli.md)。对独立战斗场景直接使用上面的 `F_Combat01` 准备与启动命令。

Moros 领取是另一项操作。使用游戏里的命运清单，选择 `QuestUnlockMoros` 并按原版领取按钮。之后可再调用同一场景的 `status` 查看 `CashedOut` 和实际余额。场景准备只写沙盒前置进度，奖励由原版领取动作发放。

谜之种子按权威存档、花圃 ID 与原版播种次数保存每席结果，允许多席抽中同一种作物。原版扣种后才登记播种结果，实际收获并清空花圃后分别入账。批量播种与一键收获逐花圃结算。附赠种子在收获时按原版升级的概率单独抽取，访客获赠种子的品种由各自作物决定。主位的作物和附赠种子均由原版发放，主位回执在确认原版到账后计入附赠种子。旧存档里仍种着的谜之种子沿用原版作物结果，并在权威有已保留席位时，按当时的席位名单与原版合格权重为访客补记一次。

战斗变体保留玩家的原版使用动作。DoorReady 报告可传给独立门操作的原生门 ID。BoonReady 提供可生成独立祝福的房间。当前进程结束后再选另一个场景启动。

```powershell
& $stage.StageCommand stop
```

`stop` 核对当前目录记录的 PID、可执行文件路径和启动时间。确认退出时返回 `stopped`。本目录没有运行进程时返回 `already-stopped`。进程归属不明确时返回具体错误。

## 读回

`status` 查找本目录记录的游戏 PID，并读取 `<Root>\profile\Hades2Together\status.txt` 中完整的新鲜快照。原有控制状态后面附有以下行。

- `stageSeat=<1..4>` 逐席报告 `reserved`、`connected`、`actor`、`inputBound` 和 `eligible`。空席和仅建立连接的席位会如实显示。
- Moros 行报告 `status`、`logUnlocked`、`logPresent`、`unlockEligible`、`completeEligible`、奖励名称与数量，以及该资源的钱包 `wallet`、累计取得 `lifetimeGained`、本轮取得 `runGained`。
- DoorReady 的 `stageDoor=<id>` 行含 `readyToUse`、`inUse`、`destination` 和 `eligible`。`eligible` 表示此门可以作为独立准备操作的目标。`readyToUse` 和 `destination` 反映当前原版门状态。
- 最后一行还报告 `saveDisabled`、`roomReady`、`partyReady` 和各场景的变体与就绪标记。花圃有 `gardenState`、`gardenReady` 和 `gardenCaptured`。房间名称和本会话实例号来自权威的 `ReadActors`，地图代际来自原版 `SessionState.MapLoads`。

准备后尚无 PID 时回报 `staged`。进程在运行但未产生完整的新鲜快照时回报 `unconfirmed`。有快照时根据当前前置条件回报 `running` 或 `ready`。进程退出后回报 `stopped`。结束后用新的目录重新准备，可重置房间、玩家会话和进度。

## 原版战役

`Campaign` 通过原版 `F_Opening01` 的新档入口开始，以私有用户目录和 `/AllowSaveLoad=false` 启动。原版 Lua 脚本从安装目录原样复制，原版进度在同一个权威进程内随换房和换夜延续。使用该场景的 `stage.ps1 start`、`status`、`stop` 和普通 A–D 客户端。首次房间就绪后，`campaignBoot` 记录世界标识、初始地图代次、任务状态和原版默认解锁。后续状态的 `intact=true` 表示仍持有最初的原版进度表。等四个原生角色和输入绑定就绪后，`partyReady=true`。

战役适配器可在同一权威进程内更新。先暂停驱动命令，再将兼容当前运行状态的版本提交给场景内的启动器。

```powershell
& $campaign.StageCommand reload-campaign -CampaignAdapter ./tools/stages/campaign-actions.lua
& $campaign.StageCommand status
```

战役和守卫的权威扩展 `tools/stages/campaign-authority.lua` 只由 `prepare-stage.ps1` 装进 Campaign、Guardian、Cauldron、EndingCredits 和 HadesSpear 场景包，成为 `hack/campaign_authority.lua`，并在配置中写入 `stageCampaignAuthority`；发行模组（`thunderstore.toml` 打包的 `src/`）不含此文件，相应请求回报 `unsupported`。用 `reload-campaign -CampaignAuthority ./tools/stages/campaign-authority.lua` 可在同一权威进程内替换它，可与 `-CampaignAdapter` 一起给出。

`reload-requested` 表示文件已经替换。检查私有 `Ship/ReturnOfModding/LogOutput.log` 的 `Lua reloaded` 和后续状态，确认载入成功。

月神赐礼沿用战役的 `stage env <id> campaign <requestId> <mapGeneration> <offeredToken>`。先使用当前 `SpellDrop` 的 `interact` 令牌，再按原版对白逐行使用当时可用的 `advance` 令牌。原版选咒界面打开后，CLI 和场景准备控制页会显示实际可用的 `spell` 选项及其特性名。每次操作都应使用最新状态中的令牌。完成回执 `stock_spell_selected` 记录所选按钮、赐礼物件、实际装备的咒语和特性，以及原版必拾物件登记的清除结果。当前装备的咒语也会出现在 `campaignFact=spell` 和控制页中。

## 原版装载路径

`RoomLogic.lua` 的 `OnPreThingCreation` 在空状态下把地图名交给 `StartNewGame`。`RunLogic.lua` 的 `StartNewRun` 按 `RoomData` 创建运行状态，`Hub_Main` 则定义在 `DeathLoopData.lua` 的 `HubRoomData`。Crossroads 场景在私有 `RoomLogic.lua` 副本中提前调用原版 `StartNewGame("F_Combat01")`，仅使用其合法的房间数据模板来初始化内存进度与英雄。引擎请求加载的地图始终是 `Hub_Main`。第一次加载选择 `Hub_Main.OnLoadEvents` 中普通的 `DeathAreaRoomTransition`，由原版挂接地图上的英雄并建立交互对象。后续进图按原版事件处理。

Moros 场景写入的前置条件来自 `RequirementsData.lua` 的 `QuestLogUnlocked`、`QuestData.lua` 的 `QuestUnlockMoros` 和 `DeathLoopData.lua` 的清单物件。原版 `OnAnyLoad` 调用 `CheckQuestStatus({ Silent = true })`，随后权威用 `IsGameStateEligible` 和资源记录读回。

默认战斗场景使用原版 `F_Combat01` 启动及原样复制的零售 Lua。DoorReady 和 BoonReady 在私有 `RunLogic.lua` 副本中为第一个房间传入原版 `EncounterData.Empty` 与 `SkipChooseReward`，沿用原版英雄、物件和门初始化。在该房间的私有 `RoomLogic.lua` 分支跳过遭遇执行，留下空的 `ActiveEncounters`。门由 `SetupDefaultDoor` 登记，场景调用原版 `CheckRoomExitsReady` 检查前置条件。祝福场景检查与 `UseLoot` 相同的敌人阻挡属性。

`Ship` 和 `Content/Scripts` 在新根目录下是实体副本。较大的原版素材目录通过 junction 读取。启动器禁用原版存读档，并把 dev save 路径、模组文件队列和输入加载器指向该目录。准备器只从游戏安装目录读取程序和素材，从加载器目录读取指定插件与可选 GUI 配置。

已检查安装版 Lua 路径、准备器的拼接锚点和房间素材。实机启动、Crossroads 四席原生绑定和命运清单交互仍需由权威运行后的读回确认。

## 场景准备控制页

在 PowerShell 启动仓库自带的本机控制服务，然后打开浏览器的
<http://127.0.0.1:27779/>，选择 **场景准备**。网页和原有的实时页、运行记录都可在游戏关闭时打开。
服务器只从以下环境变量获取本机安装位置。已经用上面的准备器创建的场景，只需位于同一个场景目录下即可列出。

~~~powershell
$env:H2T_STAGE_ROOT = 'C:\dev\h2t-stages'
$env:H2T_STAGE_GAME_ROOT = 'C:\Program Files (x86)\Steam\steamapps\common\Hades II'
$env:H2T_STAGE_PLAYER_LOADER = 'C:\dev\party-loader\d3d12.dll'
$env:H2T_STAGE_LOADER_PLUGINS = 'C:\dev\party-loader\ReturnOfModding\plugins'
.\tools\h2t.ps1
~~~

未指定场景目录时，服务使用 `%USERPROFILE%\Hades2Together\stages`。场景 ID 使用 1–48 个小写字母、数字、连字符或下划线，以字母或数字开头。准备新场景应给出新 ID。路径参数在服务器端配置。安装或加载器缺失时，准备操作会显示错误，控制页仍可读取其他场景。

下表的 CLI 参数接在 `.\tools\h2t.ps1 stage` 后面。启动、输入和设置命令都显式指定同一个 ID。网页在**所选场景**中选择该 ID。

| 网页 | CLI 参数 | 实际读回 |
| --- | --- | --- |
| 创建隔离场景 | `prepare hub Hub_Main`、`prepare moros QuestUnlockMoros Ready`、`prepare unmet QuestUnlockMoros Unmet` | 独立目录的准备请求从 `queued` 变为 `staged`，失败时显示 `error`。 |
| 创建战斗场景 | `prepare fight F_Combat01 Combat`、`prepare boon F_Combat01 BoonReady`、`prepare door F_Combat01 DoorReady` | 三种战斗前置条件分别准备。`BoonReady` 和 `DoorReady` 表示房间可以执行后续独立操作。 |
| 列出、刷新、启动、停止 | `list`、`status hub`、`start hub`、`stop hub` | 启动回报 PID。状态根据所选权威的进程归属、房间实例、载入世代和新鲜快照区分等待、运行和就绪。 |
| 连接一席或四席 | `connect hub 2`、`connect hub all` | 每席开启一个独立 TCP 玩家进程。`assigned` 来自 TCP welcome，`connected`、`actor`、`inputBound`、`eligible` 来自权威。 |
| 断开、重连 | `disconnect hub 2`、`rejoin hub 2` | 关闭或重新开启同名连接。权威保留席位，刷新可核对同房间的角色 ID。空席可稍后加入。 |
| 提交动作、发送显式零 | `input hub 1 0 0 Use`、`input hub 1 0 0` | 走该席自己的输入连接。用权威快照的 `appliedSeq` 核对实际应用。 |
| 生成敌人、清除敌人 | `env fight enemy Brawler 3 250`、`env fight kill-all` | 当前权威报告对象 ID、实际生命值及生成或清除结果。`Guard` 和 `Mage` 也可选，数量 1–8，生命值 1–1000000。 |
| 指定一席承受可致死的伤害 | `env fight kill-player 2` 或 `env fight kill-player 2 <mapGeneration>` | 新准备的战斗场景、手动战役和守卫场景支持。队列和权威回执可通过同一个请求 ID 对照。 |
| 生成祝福、领取 | `env boon boon 42 PoseidonUpgrade`、`claim boon 2 1/1/1 PoseidonWeaponBoon` | 种子范围 0–2147483647。权威报告掉落物件、宿主原版生成和访客各自的抽取。领取参数使用当前席位实际出现的机会和可领取项。 |
| 准备所选门 | `env door door <objectId>` | 门 ID 来自 `status door` 的 `stageDoor` 行。权威报告目的地、`readyToUse`、`useable`。准备成功后，使用普通的席位输入靠近并按 `Use`。 |
| 命运清单 | `quest moros status QuestUnlockMoros`、`quest moros cash-out QuestUnlockMoros`、`quest moros claim 2 QuestUnlockMoros` | 权威和席位两种入口都走原版清单。可用 `status <id>` 中发布的其他原版预言 ID 检查状态和提交。 |
| 朵拉场景 | `prepare dora-ok DoraGift Affordable`、`prepare dora-poor DoraGift Unaffordable`、`prepare dora-unmet DoraGift Ineligible` | 三个场景都加载原版十字路口。访客就位后，分别有 1、0、1 花蜜。第三种缺少原版要求的朵拉交谈记录。 |
| 报价、送礼 | `wallet dora-ok quote 2 gift:dora-first`、`wallet dora-ok spend 2 gift:dora-first <quoteId>` | 从该席 `walletResult` 读取原版报价编号和成本。扣款后用 `hubSpend` 查看实际付款人、付款状态与原版效果。 |
| 花园场景 | `prepare garden-seeded MysteryGarden Seeded`、`prepare garden-ripe MysteryGarden Harvestable` | `583640` 分别为生长中和可收获的预植地块。`583641` 是可独立种植的空地块。 |
| 种植、收获 | `garden garden-seeded plant 583641`、`garden garden-ripe harvest 583640` | `gardenPlot` 显示原版地块、种植序号及请求状态。逐席比较 `gardenOutcome` 的抽取结果和 `gardenCredit` 的实际到账。 |

命令发送结果与**权威回执**分开显示。敌人、祝福和门的设置请求会绑定所选房间的原版载入世代。世代已改变的网页请求需要刷新；房间在命令排队后切换时，以游戏的拒绝回执为准。原来的实时 `env kill-all` 继续操作普通本机权威。使用场景页或 `stage env <id> kill-all` 可明确限定到该场景。

`stage env <id> kill-player <seat> [mapGeneration]` 对当前已绑定的席位提交一次可致死的原版伤害。每次从 `stage status <id>` 刷新目标与世代，再操作下一席。原版绝处逢生和队伍倒地处理仍会执行。`playerDefeat.receipts` 显示目标席、对象 ID、生命及倒地或复活结果，`playerDefeat.room.livingSeats` 显示当前存活席。只有原版 `Hub_Main` 完成载入，回执才报告返营。

在战役中做人工测试时，用新 ID 手动 `stage prepare <id> Campaign`，再用 `stage start` 和 `stage connect <id> all`。普通手动 CLI 会拒绝已由 `campaign run` 管理的 ID。单机共用游戏进程和端口时，等自动战役释放后再启动手动包。

在已由 `campaign run` 管理的私有场景里，可显式要求击倒当前战斗的一席。

```powershell
.\tools\h2t.ps1 campaign kill-player my-campaign 2
.\tools\h2t.ps1 campaign status my-campaign
```

可在席号之后附上当前房间世代。驱动在动作空闲时，把原房间中该席确切角色的请求交给原版伤害入口。期间换房或换角会使待办过期。一次只能有一条待办。`campaign status` 的 `playerDefeat` 显示待办和原版结果，`stage status` 保留该场景的多个原生回执。击倒、原版复活和返营据各自回执读回，排队只表示请求进入调度。已在运行的旧场景必须本身支持 `playerDefeat` 才能使用这条命令。

### 守卫

在场景页选择 **守卫 · 独立战斗**，指定守卫和场景 ID，依次准备、启动和连接四席。相同的 CLI 操作如下。

```powershell
.\tools\h2t.ps1 stage prepare hecate Guardian Hecate
.\tools\h2t.ps1 stage status hecate
.\tools\h2t.ps1 stage start hecate
.\tools\h2t.ps1 stage connect hecate all
.\tools\h2t.ps1 stage status hecate
```

等到 `state=staged` 再启动，权威开始轮询后再连接。包状态 `staged` 只确认文件已生成。`guardian.world` 的 `map`、`generation`、`encounter` 和 `encounterState` 来自加载后的原版权威。匹配当前预设房间和遭遇时，`scoped=true`。`guardian.facts` 报告存活对象 ID、生命、阶段与受阻原因。已有 Hades II 权威运行时，场景启动会拒绝占用游戏进程和原有端口。

四席收到 TCP 欢迎回执后，若原版开场正在等待下一句，先使用当前发布的 `advance` 动作，再核对各席 `inputBound=true` 和不同的角色 ID。开场期间原版演出会延迟角色绑定。

| 变体 | 原版房间 | 普通遭遇 |
| --- | --- | --- |
| Hecate | `F_Boss01` | `BossHecate01` |
| Scylla | `G_Boss01` | `BossScylla01` |
| Cerberus | `H_Boss01` | `BossInfestedCerberus01` |
| Chronos | `I_Boss01` | `BossChronos01` |
| Polyphemus | `N_Boss01` | `BossPolyphemus01` |
| Eris | `O_Boss01` | `BossEris01` |
| Prometheus | `P_Boss01` | `BossPrometheus01` |
| Typhon | `Q_Boss01` | `BossTyphonHead01` |

网页在 **守卫遭遇** 中列出当前可执行的原版动作。CLI 从同一份 `status` 读取 `guardian.world.generation` 和所选 `guardian.offers[].guardianOffer`，再提交请求。

```powershell
$status = .\tools\h2t.ps1 stage status hecate | ConvertFrom-Json
$offer = $status.guardian.offers | Where-Object kind -eq clear | Select-Object -First 1
if ($offer) {
    .\tools\h2t.ps1 stage env hecate guardian phase-1 $status.guardian.world.generation $offer.guardianOffer
}
```

为每个新动作使用不同的请求 ID。用 `guardian.acks` 核对此请求的原版回调结果，再刷新。`clear` 按原版目标及其当前阶段执行一次操作，护盾、无敌、共享生命和演出仍由原版处理。遇到原版的下一句等待器时，刷新并执行新的 `advance`。同一清场请求等待原版结算页时，使用发布的 `close`。子请求的台词或菜单回执与父请求的回调返回各自独立。遭遇结束以 `encounterState=complete` 为准，原版退出后的房间以新的实际房间和世代为准。选择、走位、战斗机制及出口仍可走常规席位输入。当前无可用动作时，查看等待器、阻塞原因与目标，再按游戏要求操作。

守卫包从禁用读写存档的新局直接加载所选原版房间。该次起点和战斗结果归属 `Guardian` 场景，独立于从原版开场开始的战役进度。

#### 地表单场复跑与只读复验

地表四位守卫各有独立起点。选择要验的守卫，给它的原材料设置零余额，再用公开 CLI 启动场景并连接四席。例如复跑普罗米修斯，只需准备这一房。

```powershell
.\tools\h2t.ps1 stage prepare p-check Guardian Prometheus -Prerequisite @('resource:MixerPBoss=0')
.\tools\h2t.ps1 stage status p-check
# 看到 staged 后启动，权威开始轮询后连接四席。
.\tools\h2t.ps1 stage start p-check
.\tools\h2t.ps1 stage connect p-check all
python -B tools/campaign/guardian_scene.py drive p-check .\evidence\prometheus
```

| 守卫 | 首领房 | 领取后应增加的材料 |
| --- | --- | --- |
| Polyphemus | `N_Boss01` | `MixerNBoss` |
| Eris | `O_Boss01` | `MixerOBoss` |
| Prometheus | `P_Boss01` | `MixerPBoss` |
| Typhon | `Q_Boss01` | `MixerQBoss` |

驱动使用同一个 `stage status` 和 `stage env <id> guardian …` 入口。它在四席可操作后，提交指向实际守卫的 `clear`，处理该战发布的原对白或 `RunClear` 按钮，核对原遭遇完成、原物件领取回调及余额增加，再过原房指派的出口。抵达证据包括下一房载入和原四个 TCP 连接重新绑定。采集来自 `serve` 专服，四席通过托管 TCP 客户端连接。中断后重复相同的 `drive` 命令即可在同一进程、同一目录接续。超时时可在 `views.jsonl` 和 `commands.jsonl` 查看最后的原报价、请求和失败原因。

提丰止风用同一场验证普通掉落与额外掉落。只预置已拥有的止风咒和两种资源的零余额。受测击败记录应由原胜利回调首次写入。

```powershell
.\tools\h2t.ps1 stage prepare q-storm-check Guardian Typhon -Prerequisite @('world-upgrade:WorldUpgradeStormStop','resource:MixerQBoss=0','resource:MixerMythic=0')
.\tools\h2t.ps1 stage status q-storm-check
.\tools\h2t.ps1 stage start q-storm-check
.\tools\h2t.ps1 stage connect q-storm-check all
python -B tools/campaign/guardian_scene.py drive q-storm-check .\evidence\typhon
```

成功时 `verified` 目录含单场结果和里程碑索引。止风场另核原 `CheckTyphonReward` 回调、`TyphonDefeatedWithStormStop` 的变化，以及两个不同物件各自的原 `UseConsumableItem` 和钱包增量。可以在游戏关闭时复验封存的 `authority.json`、`views.jsonl` 和 `commands.jsonl`。单用 `replay` 只读原文件。加 `--out` 会把重新生成的索引写到指定位置，加 `--check-decisions` 可用当前驱动逐项核对记录中的选择。

```powershell
python -B tools/campaign/guardian_scene.py replay .\evidence\typhon --check-decisions --out .\verified\typhon
.\tools\h2t.ps1 campaign milestones --segment .\verified\typhon\guardian_typhon.json --segment .\verified\typhon\typhon_after_storm_stop.json
```

逐房验收会保留各自的进程、房间与四席连接。查询同夜连续路线时，使用该战役的 `campaign milestones --journal`。

### 十字路口奖励操作

分别准备所需场景，启动后检查 `roomReady`、`giftFixture.ready` 或 `gardenReady`，再运行 `stage connect <id> all`。连接状态由 `partyReady` 单独报告。莫罗斯和朵拉场景在访客的原生角色首次绑定时，将其一次性放到原版交互物附近。`hubProximity` 显示当前距离和范围。花园的预植场景在四席保留后记录本次预植的受益名单，见 `gardenCaptured`。

- **预言。** 在命运清单中选择原版预言，或将目录中的准确 ID 传给 `stage quest <id> status <quest>`。隔离权威的 `cash-out` 可直接调用原版清单处理器。席位的 `claim` 通过自己的 TCP 连接提交，权威检查当前房间实例、本人角色和命运清单距离。两种都使用原版任务资格。领取后用 `hubQuest` 核对原版状态和结算进度，用 `hubQuestCredit` 分别确认宿主原版到账和访客钱包到账。Ready 和 Unmet 都可以提交请求并观察不同结果。
- **钱包与送礼。** 在控制页选一个已连接的访客席位并获取报价。`hubWallet` 输出该席余额，`walletResult` 输出报价、拒绝原因或提交状态。赠送后，`hubSpend` 分别显示扣款和礼物、对话、纪念品记录。首份礼物是共享进度。其他席可以再次尝试报价以查看原因并核对余额。原版演出若中断，已付款的回执会保留，未完成的效果按实际记录显示。Dora 变体的花蜜只作为隔离场景的初始余额。
- **神秘种子。** 通过所选地块的按钮种植或收获，命令绑定当前载入世代和种植序号。`gardenOutcome` 显示各席作物、资源及已发生的额外种子判定，`gardenCredit` 显示对应事件实际计入的资源。普通生长时间由游戏决定。可直接启动 Harvestable 场景验证收获。

控制页和 `stage status <id>` 读取隔离权威的所有席位。实际玩家使用自己的连接，在游戏内 **My rewards** 或普通 `player.ps1` 的 `status` 查看本人钱包、预言和花园结果。玩家 CLI 使用 `quest claim <quest>`、`wallet quote gift:dora-first` 和 `wallet spend gift:dora-first <quoteId>`。与原版命运清单或朵拉的距离仍适用。宿主使用原版交互。花园的隔离 CLI 和网页按钮由本机隔离权威操作，正常游戏的种植和收获使用原版花园。

当前原生四席输入适配器绑定角色需要 `AllowSaveLoad=false`。这些场景用于验证进程内的权威状态和席位回执，关闭场景进程即结束该次隔离进度。

## 原版片尾分段验收

用 `EndingCredits` 直达冥府之家的塞勒涅送别。场景预置了重建房间和已经看过的家人对白；塞勒涅的送别、终场十一句及片尾结果都由原版继续。

```powershell
.\tools\h2t.ps1 stage prepare ending-proof EndingCredits
.\tools\h2t.ps1 stage status ending-proof
.\tools\h2t.ps1 stage start ending-proof
.\tools\h2t.ps1 stage connect ending-proof all
python -B tests/campaign_milestone_credits.py ending-proof <evidence-directory>
```

准备状态为 `staged` 时可启动。采集程序从同一目录恢复已有请求，通过公开 CLI 使用现场的塞勒涅及逐句对白动作。实际游戏先载入 `EndCredits01`，再播放终场对白，最后开启原版滚动与 306 秒计时。验收分别核对真实载图、十一行回应、结局标志与雕塑，以及同四条连接在十字路口重新可操作。

`python -B tests/campaign_milestone_credits.py ending-proof <evidence-directory> --replay` 仅读取原始记录。达到的阶段分别生成 `credits_started.json`、`finale.json` 和 `credits_finished.json`，可用 `campaign milestones --segment <index.json>` 查询。

同一份清单可以读取连续战役和多次独立的四人场景。向 `--journal` 提供含 `events.jsonl`、`owner.json` 的目录。每个 `--segment` 可指向一个结果索引，或指向内含 `<milestone>.json` 索引及其原始证据的目录。

```powershell
.\tools\h2t.ps1 campaign milestones --journal <战役目录> --segment <地下守卫证据目录> --segment <片尾证据目录> --json
```

`coverage.covered` 按主线项目去重统计连续战役和四人实机结果。`coverage.journalVerified` 单列连续战役的完成数。地下、地表各自列出已验及待验的守卫，四个子项到齐即计入分段覆盖，`coverage.sameNight` 仍取连续战役的原始记录。安装版脚本和已准备场景列在 `independent` 中。

## 冥王长矛

`HadesSpear` 直接从通关塔耳塔罗斯后的卧室 `I_PostBoss01` 开始。将扎格列欧斯的前置对白作为独立测试的起点。

```powershell
.\tools\h2t.ps1 stage prepare spear-proof HadesSpear -Prerequisite @('dialogue:ZagreusPastMeeting04_3')
.\tools\h2t.ps1 stage status spear-proof
.\tools\h2t.ps1 stage start spear-proof
.\tools\h2t.ps1 stage connect spear-proof all
python -B tests/campaign_milestone_spear.py spear-proof <evidence-directory>
```

采集程序先核对四席可操作、取用记录和积分均为零，然后使用原梦床。长矛获得原版交互提示后才提交取用，并从相同角色连接读回原动作、当前与累计积分各一。离线复播可在同一命令后加 `--replay`。
