# M0 G1/G17: is `trio reset new <map>` (cold boot straight into the map) the
# same room as arriving there through the stock door (stock LeaveRoom from the
# room before it, `trio enter`)? One pair per room class; the same server
# readbacks for both, compared field by field (docs/milestone.md records the
# result). Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner mprim --expect 25m --cmd "& .\tools\milestone\equivalence.ps1 -Out <dir>"
param([string]$Out = "$env:TEMP\h2t-mprim-equivalence", [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"

# Class, the map, and the room the stock door is taken from (none: no stock door into it from a room).
$pairs = @(
    @{ class = 'opening (new save)'; map = 'F_Opening01'; from = $null },
    @{ class = 'combat'; map = 'F_Combat01'; from = 'F_Opening01' },
    @{ class = 'biome intro'; map = 'G_Intro'; from = 'F_PostBoss01' },
    @{ class = 'guardian'; map = 'F_Boss01'; from = 'F_PreBoss01' },
    @{ class = 'biome intro with a room event'; map = 'I_Intro'; from = 'H_PostBoss01' },
    @{ class = 'surface opening'; map = 'N_Opening01'; from = $null }
)
$fields = @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.CurrentRoom.ChosenRewardType', 'CurrentRun.CurrentRoom.ForceLootName',
    'CurrentRun.RunDepthCache', 'CurrentRun.BiomeDepthCache', 'CurrentRun.EnteredBiomes', 'CurrentRun.BiomesReached', 'CurrentRun.RoomCountCache',
    'CurrentRun.RemainingClockworkGoals', 'CurrentRun.Money', 'CurrentRun.Hero.MaxHealth', 'CurrentRun.CurrentRoom.NextRoomSet',
    'GameState.IllegalConversationModification', 'GameState.RoomsEntered')

function Snapshot([string]$Tag) {
    $v = Read-State $fields
    $fp = Trio @('fingerprint')
    $v['enemies'] = "$($fp.server.enemies)"
    $v['doors'] = "$($fp.server.doors)"
    $v['history'] = "$($fp.server.history)"
    Note "snapshot $Tag`: $(($v.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')"
    return $v
}

if (!$NoRecord) { $null = Trio @('record', 'start', 'mprim-equivalence') }
$table = @()
try {
    foreach ($p in $pairs) {
        Note "`n## $($p.class): $($p.map)"
        $null = Trio @('reset', 'new', $p.map)
        $null = Trio @('wait', 'guests=' + $p.map, '--timeout', '60')
        $direct = Snapshot "direct $($p.map)"
        if (!$p.from) {
            Row "G1 $($p.map)" 'cold boot' "trio reset new $($p.map)" (($direct.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') ($direct['map'] -ceq $p.map)
            $table += [ordered]@{ class = $p.class; map = $p.map; from = '-'; same = @(); differ = @(); direct = $direct }
            continue
        }
        $null = Trio @('reset', 'new', $p.from)
        $null = Trio @('wait', 'guests=' + $p.from, '--timeout', '60')
        $null = Trio @('enter', $p.map)
        $null = Trio @('wait', 'guests=' + $p.map, '--timeout', '60')
        $stock = Snapshot "stock door $($p.from) -> $($p.map)"
        $same = @(); $differ = @()
        foreach ($k in $direct.Keys) {
            if ($direct[$k] -ceq $stock[$k]) { $same += $k } else { $differ += "$k direct=$($direct[$k]) door=$($stock[$k])" }
        }
        Note "same: $($same -join ', ')"
        Note "differ: $($differ -join ' | ')"
        $encounterSame = $direct['CurrentRun.CurrentRoom.Encounter.Name'] -ceq $stock['CurrentRun.CurrentRoom.Encounter.Name']
        Row "G1 $($p.map)" "direct: cold boot; door: reset new $($p.from)" "reset new $($p.map) vs enter $($p.map)" ("same: $($same -join ',') | differ: $($differ -join ' | ')") ($direct['map'] -ceq $p.map -and $stock['map'] -ceq $p.map)
        $table += [ordered]@{ class = $p.class; map = $p.map; from = $p.from; same = $same; differ = $differ; encounterSame = $encounterSame; direct = $direct; stock = $stock }
    }
} finally {
    Save-Rows
    [IO.File]::WriteAllText((Join-Path $Out 'equivalence.json'), ($table | ConvertTo-Json -Depth 6), $utf8)
    if (!$NoRecord) { $null = Trio @('record', 'stop') -Soft }
}
Note "`nfailures: $($script:failures.Count)"
