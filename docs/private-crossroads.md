# 十字路口私有进度档

同一队伍可重开一份命名进度档。每次启动从原版十字路口进入，1 号席使用原版英雄，2–4 号席使用各自的联机角色。新档为空，原版预言、菜圃和送礼仍需通过游戏内条件解锁。两次启动之间保留已提交的预言、原版资源余额与累计收支、送礼记录和信物、种植次数与成熟状态，以及各席的钱包、支出回执和冻结的神秘种子结果。

这个进度档只覆盖十字路口共享奖励及其所需状态。重开时会重建原版世界，不会续接战斗、位置、整套原版档案或未提交的玩法。独立 QA 场景仍由 [场景准备](stage-setup.md) 管理。

## 创建、重开和停止

先安装支持 Steam v1.143476 的 Hades2Together 预览版。创建时会从当前安装清单读取游戏和插件位置，验证原版文件、加载器和显式启用标记。关闭已打开的 Hades II 后，运行以下命令。

```powershell
# 跨机器连接时，可在创建前指定主机的局域网 IPv4 地址。
# $env:H2T_PROFILE_BIND_ADDRESS = '192.168.1.20'
.\tools\h2t.ps1 profile create night-team Ari "Kai and Co" Mo Sol
.\tools\h2t.ps1 profile status night-team
.\tools\h2t.ps1 profile stop night-team
.\tools\h2t.ps1 profile open night-team
```

档名可含 1–48 个小写 ASCII 字母、数字、下划线或连字符，首字符需为字母或数字。省略四个名字时使用 `PlayerA` 到 `PlayerD`。每名玩家在普通 `play` 配置中使用自己的保留名字，设置 `serverAddress` 为状态中显示的地址，`playerPort` 为 `27780`。名字区分大小写。已保留的名字用于重连、归属和奖励，并不提供网络认证，局域网地址仅适用于可信队伍。

从同一环境运行 `tools/h2t.ps1` 可打开本机控制页。在 **十字路口私有进度档** 中执行创建、重开、查看状态或保存并停止。已加入的玩家可借助普通客户端读取自己席位的预言、钱包、送礼和花园状态。

## 离线导入与分段验证

`profile import <新档名> <checkpoint.0 或 checkpoint.1>` 使用 `texlua.exe` 校验并导入指定帧。两个槽位都存在时，可按文件名选定所需一帧。新档保留该帧的世代、名单和进度，使用新的档名与沙盒。导入拒绝覆盖已有目录，源帧保持原样。首次 `profile open` 才检查本地预览运行时并准备启动。默认使用常规私有档目录，也可在同一个 PowerShell 会话中设置绝对路径 `H2T_PROFILE_STORE`，将导入、查看和后续启动指向临时私有目录。

隔离测试可设置 `H2T_PROFILE_TEST_ROOT` 为独立的绝对本地目录。该目录需已有安装器生成的 `Hades2Together/Preview`，其清单指向测试用游戏副本。预览清单、游戏和插件仍使用常规校验，启动锁和序号也写入该测试根。未设置时沿用当前 Windows 用户的预览及档案路径。

有 G93 归档访问权限时，从仓库根目录运行以下离线验收命令。

```powershell
$archive = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\XjG34vAm6H23\campaign-g93-checkpoint'
$frame = Join-Path $archive 'checkpoint.1'
$sourceHash = (Get-FileHash -LiteralPath $frame).Hash
$env:H2T_PROFILE_STORE = Join-Path ([IO.Path]::GetTempPath()) ('h2t-g93-' + [Guid]::NewGuid().ToString('N'))
.\tools\h2t.ps1 profile import g93-garden-check $frame
$status = .\tools\h2t.ps1 profile status g93-garden-check | ConvertFrom-Json
$status | Select-Object privateProfile, authority, checkpoint, checkpointState, importedFrom
$status.roster
$status.progress | Where-Object { $_ -match '^committedPlot .*ripe=true$|^committedWallet seat=1 ' }
if ($status.importedFrom.sha256 -cne $sourceHash -or (Get-FileHash -LiteralPath $frame).Hash -cne $sourceHash) {
    throw 'Archive checksum mismatch'
}
```

导入后应显示 `authority=stopped`、`checkpointState=imported`、检查点 `1`、源档名 `campaign-g93`、四个保留席 `PlayerA` 至 `PlayerD`，以及第 3 和第 5 号地块的 `PlantFNightshadeSeed` 已成熟。主控 `PlantFNightshade` 起始余额为 0，未列出的资源表示余额为 0。此时 `current` 为空，`progress` 来自导入帧。

实机验收需要支持的预览版、空闲的 Steam 游戏和为本次测试空出的联机端口。沿用上一步的临时目录设置，执行 `.\tools\h2t.ps1 profile open g93-garden-check`。确认新档进入原版 `Hub_Main`，四名测试玩家在新实例各自接入后，读取 `profile status` 的 `roster` 和 `current`，核对名单、两个成熟地块与首席资源。用主控走到原版地块 `558335`，确认当前原版焦点指向该实物后按一次原版交互。待演出结束，核对该地块清除、旁边的 `558337` 仍成熟及首席 `PlantFNightshade` 的实际入账，再用 `profile stop` 保存到新档。这里测试私有场景中的原版交互。原战役请求 `c2002` 的自动导航需单独用战役方式验收。

帧恢复上面列出的原版进度与各席账本，以及作物槽位、种子、成长和已提交的结果。进入新世界时，原版会重建对象和席位绑定。原战役世代 G93、夜次 13、角色位置、实时战斗、正在运行的回调、网络连接、请求队列和旧战役账本留在原始证据里。导入只读取选中的 `checkpoint.N`。`stock-state.tsv` 和 `events.jsonl` 用于离线比对。若只需固定的成熟神秘种子场景，可使用 `stage prepare garden-ripe MysteryGarden Harvestable`。

## 检查点状态

- `starting` 表示权威进程在初始化。`pending` 表示当前无法提交，例如正在对话、菜单尚未关闭，或游戏还未返回十字路口。`failed` 会显示原因及上一次提交的编号。
- `committed` 表示当前可持久化的十字路口状态已提交到该编号。状态中的 `progress` 是已提交的快照，`current` 是权威目前看到的玩法状态。断开连接或突然关闭窗口时，以最近的成功检查点为准。
- `stop` 只在原版十字路口完成检查点后停止拥有该进度档的进程。停止前会单独写入与该编号对应的进度摘要，之后仍可读取，即使实时状态文件未更新。如果无法确认并写入检查点和摘要，权威进程继续运行。结束当前操作、关闭游戏内菜单后，可再次请求停止。旧的停止回执只有编号时，缺少同一编号的摘要会显示为不可用。

默认档案目录是 `%LOCALAPPDATA%\Hades2Together\CrossroadsProfiles\<name>`。该目录保存名单、模组、单独的运行目录和两份交替写入的版本化检查点。启动复用现有 Steam 游戏文件，并把 `USERPROFILE` 和原版开发存档路径都指向档案的沙盒，原版存档保持禁用。检查点记录在同一目录写入并关闭，然后发布到下一槽位，上一份提交仍可读取。重开会校验长度、校验和、档名、首席与名单。发现一份损坏的槽位时，状态会显示恢复提示。如果无法读出任何曾经提交的检查点，进度档不会以空档继续。
