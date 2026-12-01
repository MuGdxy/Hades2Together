# M0 S0 edges 0.1-0.3 on the resident trio with the milestone primitives
# (docs/milestone.md, docs/research/milestone-transitions.md §3 S0). Each edge
# is pre-state (reset new / preset / checkpoint, CLI only) -> one action ->
# post-state read back by trio wait / state get on the server and both guests
# (D035/D038/D053). Run inside the lock (it reloads this checkout first):
#   .\tools\h2t.ps1 trio run --owner mprim --expect 25m --cmd "& .\tools\milestone\live-s0.ps1 -Out <dir> [-Restart]"
# -Restart: after the checkpoint is saved, restart the trio (server process
# killed, trio recover) so edge 0.3 restores it from its file (M0 G3).
# Output: <Out>\live.md (every command and reply), <Out>\readbacks.json.
param([string]$Out = "$env:TEMP\h2t-mprim-s0", [switch]$Restart, [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"

if (!$NoRecord) { $null = Trio @('record', 'start', 'mprim-s0') }
try {
    # ---- 0.1 cold boot into F_Opening01 --------------------------------------------
    Note "`n## 0.1 new save -> F_Opening01`npre: GameState = nil (the reset clears it at OnPreThingCreation); action: stock StartNewGame(F_Opening01)"
    $r = Trio @('reset', 'new', 'F_Opening01')
    $w1 = Trio @('wait', 'map=F_Opening01', '--timeout', '30')
    $w2 = Trio @('wait', 'guests=F_Opening01', '--timeout', '60')
    $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'GameState.RunHistory', 'GameState.CompletedRunsCache',
        'GameState.IllegalConversationModification', 'CurrentRun.CurrentRoom.ChosenRewardType', 'map')
    $g = Guests
    $ok = @((Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'OpeningEmpty') "0.1 encounter OpeningEmpty ($($v['CurrentRun.CurrentRoom.Encounter.Name']))"),
        (Check ($v['GameState.RunHistory'] -ceq '{}' -and $v['GameState.CompletedRunsCache'] -ceq '0') '0.1 RunHistory empty, CompletedRunsCache 0'),
        (Check ($v['GameState.IllegalConversationModification'] -ceq 'nil') '0.1 GameStart map: saving stays allowed (RoomLogic.lua:150)'),
        (Check ($g.guest1 -cmatch 'seat=1 room=F_Opening01/F_Opening01' -and $g.guest2 -cmatch 'seat=2 room=F_Opening01/F_Opening01') '0.1 both guests seated and on F_Opening01'),
        (Check ($g.guest1 -cmatch 'persist\+0 platform\+0' -and $g.guest2 -cmatch 'persist\+0 platform\+0') '0.1 guests: no persistence / platform calls (D040)')) -notcontains $false
    Row '0.1' 'GameState=nil (cold boot)' 'trio reset new F_Opening01 (stock StartNewGame)' ("server map=$($v.map) encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) RunHistory=$($v['GameState.RunHistory']) " +
        "reward=$($v['CurrentRun.CurrentRoom.ChosenRewardType']) ($($r.ms.total) ms); G1 $($g.guest1); G2 $($g.guest2)") $ok

    # ---- 0.2 F_Opening01 -> F_Combat01 through the stock door ---------------------
    Note "`n## 0.2 F_Opening01 -> F_Combat01`npre: 0.1 post-state (OpeningEmpty completes by itself, exits unlock); action: exit vote seat 1 start, seat 2 confirm (stock LeaveRoom, ChooseNextRoomData)"
    $null = Trio @('wait', 'cleared', '--timeout', '30')
    $null = Trio @('wait', 'door=unlocked', '--timeout', '60')
    $pre = Read-State @('CurrentRun.CurrentRoom.Encounter.Completed', 'map')
    $start = Trio @('exit', '1', 'start')
    $null = Trio @('exit', '2', 'confirm')
    # The vote can be decided (exitVoteSeconds = 1, both confirmed) before the wait starts: count from the start.
    $at = if ([string]$start.reply -cmatch ' at=([0-9.]+)') { $Matches[1] } else { throw "no at= in $($start.reply)" }
    $null = Trio @('wait', 'exit=go', '--after', $at, '--timeout', '30')
    $null = Trio @('wait', 'map=F_Combat01', '--timeout', '60')
    $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
    $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.ForceLootName', 'CurrentRun.CurrentRoom.ChosenRewardType',
        'CurrentRun.RoomHistory[1].Name', 'map')
    $g = Guests
    $ok = @((Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'FIntroFight') "0.2 encounter FIntroFight ($($v['CurrentRun.CurrentRoom.Encounter.Name']))"),
        (Check ($v['CurrentRun.RoomHistory[1].Name'] -ceq 'F_Opening01') '0.2 F_Opening01 in RoomHistory (stock LeaveRoom)'),
        (Check ($g.guest1 -cmatch 'room=F_Combat01/F_Combat01' -and $g.guest2 -cmatch 'room=F_Combat01/F_Combat01') '0.2 both guests followed into F_Combat01')) -notcontains $false
    Row '0.2' "F_Opening01, encounter completed=$($pre['CurrentRun.CurrentRoom.Encounter.Completed']), exits unlocked" 'trio exit 1 start; trio exit 2 confirm (D039 vote, stock door)' ("server map=$($v.map) encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) " +
        "reward=$($v['CurrentRun.CurrentRoom.ChosenRewardType'])/$($v['CurrentRun.CurrentRoom.ForceLootName']) history[1]=$($v['CurrentRun.RoomHistory[1].Name']); G1 $($g.guest1); G2 $($g.guest2)") $ok
    $saved = Trio @('checkpoint', 'save', 'mprimFCombat01')
    $null = Check ($saved.checkpoint -cmatch 'stored=file') "checkpoint mprimFCombat01 written to its file ($($saved.checkpoint))"

    # ---- G3: the checkpoint outlives the server's memory -------------------------
    if ($Restart) {
        Note "`n## G3 restart: kill the server process, trio recover, then restore from the file"
        $info = Get-Content -Raw "$env:USERPROFILE\Hades2Together\trio-shared\package\trio.json" | ConvertFrom-Json
        $pidLine = Get-Content -Raw "$($info.Root)\server.pid"
        $serverPid = [int](($pidLine -split ' ')[0])
        Stop-Process -Id $serverPid -Force
        $null = Trio @('recover')
        Note "server restarted (old pid $serverPid)"
    } else {
        Note "`n## G3: drop the server's memory copy (as a restart does), the reset reads the file"
        $null = Trio @('checkpoint', 'forget', 'mprimFCombat01')
    }

    # ---- 0.3 F_Combat01 cleared --------------------------------------------------
    Note "`n## 0.3 F_Combat01 cleared`npre: checkpoint mprimFCombat01 restored from its file, god all lock; action: env clear (stock Kill of every wave)"
    $r = Trio @('reset', 'mprimFCombat01')
    $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
    $null = Trio @('god', 'all', 'lock')
    $pre = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.Encounter.Completed', 'GameState.EncountersCompletedCache.FIntroFight')
    $fromFile = [string]$r.serverStatus -cmatch 'fromFile=true'
    $null = Check $fromFile "0.3 pre: restored from the file ($($r.serverStatus))"
    $null = Trio @('env', 'clear')
    $null = Trio @('wait', 'cleared', '--timeout', '60')
    $reward = Trio @('wait', 'reward', '--timeout', '30')
    $list = Trio @('reward', 'list', '1')
    $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Completed', 'GameState.EncountersCompletedCache.FIntroFight', 'map')
    $g = Guests
    $rewardRows = (@($list.rows) -join '; ')
    $ok = @((Check ($v['CurrentRun.CurrentRoom.Encounter.Completed'] -ceq 'true' -and $v['GameState.EncountersCompletedCache.FIntroFight'] -ceq '1') '0.3 FIntroFight completed and recorded'),
        (Check ($rewardRows -cmatch 'ApolloUpgrade') "0.3 the forced Apollo reward is in the room ($rewardRows)"),
        (Check ($g.guest1 -cmatch 'room=F_Combat01/F_Combat01' -and $g.guest2 -cmatch 'room=F_Combat01/F_Combat01') '0.3 both guests in the cleared room')) -notcontains $false
    Row '0.3' "checkpoint mprimFCombat01 from file (fromFile=$fromFile): encounter=$($pre['CurrentRun.CurrentRoom.Encounter.Name']) completed=$($pre['CurrentRun.CurrentRoom.Encounter.Completed']); god all lock" 'trio env clear (stock Kill per wave)' ("server encounter completed=$($v['CurrentRun.CurrentRoom.Encounter.Completed']) " +
        "FIntroFight=$($v['GameState.EncountersCompletedCache.FIntroFight']) reward id=$($reward.value) [$rewardRows]; G1 $($g.guest1); G2 $($g.guest2)") $ok
} finally {
    Save-Rows
    if (!$NoRecord) { $null = Trio @('record', 'stop') -Soft }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
