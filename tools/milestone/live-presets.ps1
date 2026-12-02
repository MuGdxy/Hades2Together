# Live readbacks of the milestone state primitives on the resident trio
# (docs/milestone.md §2): presets written around the stock StartNewRun are
# seen by the stock encounter choice, invariant violations are refused on the
# live game, wait conditions read the written fields, dump exports a preset.
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner mprim --expect 20m --cmd "& .\tools\milestone\live-presets.ps1 -Out <dir>"
#   P1  F_Opening01 with P1-pre: OpeningEmpty needs no Apollo use, FCastTutorialFight is forced once
#       OpeningEmpty is done and it is not (EncounterData.lua:435-470, 622-636)
#   P2  F_Opening01 with P2: FCastTutorialFight done -> OpeningGeneratedF; run caches from RunHistory
#   P3  live writes that break a stock invariant are refused and change nothing
#   P4  live writes and the wait conditions that read them
#   P5  state dump against a base preset
param([string]$Out = "$env:TEMP\h2t-mprim-presets", [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"

function Same($A, $B) { return (($A.Keys | Where-Object { $A[$_] -cne $B[$_] }).Count -eq 0) }

if (!$NoRecord) { $null = Trio @('record', 'start', 'mprim-presets') }
try {
    # ---- P1 ---------------------------------------------------------------------
    Note "`n## P1 reset new F_Opening01 --preset P1-pre"
    $r = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P1-pre')
    $null = Trio @('wait', 'guests=F_Opening01', '--timeout', '60')
    $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'GameState.UseRecord.ApolloUpgrade', 'GameState.TextLinesRecord.ApolloFirstPickUp',
        'GameState.RunHistory', 'GameState.CompletedRunsCache')
    $g = Guests
    $ok = @((Check ([string]$r.serverStatus -cmatch 'preset=P0>P1-pre writes=(\d+) written=\1') "P1 every write applied ($($r.serverStatus))"),
        (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'FCastTutorialFight') "P1 stock encounter choice saw the preset: FCastTutorialFight ($($v['CurrentRun.CurrentRoom.Encounter.Name']))"),
        (Check ($v['GameState.UseRecord.ApolloUpgrade'] -ceq '1' -and $v['GameState.RunHistory'] -ceq '{}' -and $v['GameState.CompletedRunsCache'] -ceq '0') 'P1 preset fields read back'),
        (Check ($g.guest1 -cmatch 'room=F_Opening01/F_Opening01' -and $g.guest2 -cmatch 'room=F_Opening01/F_Opening01') 'P1 both guests followed')) -notcontains $false
    Row 'P1' 'cold boot + preset P1-pre (opening night done, RunHistory empty)' 'trio reset new F_Opening01 --preset P1-pre' ("encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) " +
        "UseRecord.ApolloUpgrade=$($v['GameState.UseRecord.ApolloUpgrade']) CompletedRunsCache=$($v['GameState.CompletedRunsCache']); G1 $($g.guest1); G2 $($g.guest2)") $ok

    # ---- P2 ---------------------------------------------------------------------
    Note "`n## P2 reset new F_Opening01 --preset P2"
    $r = Trio @('reset', 'new', 'F_Opening01', '--preset', 'P2')
    $null = Trio @('wait', 'guests=F_Opening01', '--timeout', '60')
    $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'GameState.CompletedRunsCache', 'GameState.ClearedRunsCache', 'GameState.ClearedUnderworldRunsCache',
        'GameState.RunHistory[1].RunResult', 'GameState.RunHistory[2].RunResult', 'GameState.RunHistory[2].Hero', 'GameState.RunHistory[2].ActivationRecord',
        'GameState.TextLinesRecord.HecateAboutChronosBossW01', 'GameState.LastBossHealthBarRecord.Chronos')
    $ok = @((Check ([string]$r.serverStatus -cmatch 'preset=P0>P1-pre>P1>P2a>P2 writes=(\d+) written=\1') "P2 every write applied"),
        (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq 'OpeningGeneratedF') "P2 FCastTutorialFight done -> OpeningGeneratedF ($($v['CurrentRun.CurrentRoom.Encounter.Name']))"),
        (Check ($v['GameState.CompletedRunsCache'] -ceq '2' -and $v['GameState.ClearedRunsCache'] -ceq '1' -and $v['GameState.ClearedUnderworldRunsCache'] -ceq '1') 'P2 run caches recomputed from RunHistory'),
        (Check ($v['GameState.RunHistory[2].Hero'] -ceq '{}' -and $v['GameState.RunHistory[2].ActivationRecord'] -ceq '{}') 'P2 RunHistory entries are stock run tables (RunStateInit, Hero)')) -notcontains $false
    Row 'P2' 'cold boot + preset P2 (one underworld clear in RunHistory)' 'trio reset new F_Opening01 --preset P2' (($v.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ') $ok

    # ---- P3 ---------------------------------------------------------------------
    Note "`n## P3 refused writes on the live game"
    $before = Read-State @('CurrentRun.TextLinesRecord.NotSaid', 'GameState.CompletedRunsCache', 'GameState.WorldUpgrades.WorldUpgradeAltRunDoor', 'GameState.Resources.PlantFMoly')
    $refusals = @()
    foreach ($set in @(@('CurrentRun.TextLinesRecord.NotSaid=true', 'GameState.Resources.PlantFMoly=7'), @('GameState.CompletedRunsCache=5'),
            @('GameState.WorldUpgrades.WorldUpgradeAltRunDoor=true'), @('GameState.Resources.NotAResource=1'))) {
        $res = Trio (@('state', 'set') + $set) -Soft
        $refusals += [ordered]@{ set = ($set -join ' '); refused = ($null -eq $res) }
    }
    # Error records wrap mid-word at the console width: join the lines before matching.
    $logText = [IO.File]::ReadAllText($script:log) -replace '\r?\n', ''
    $after = Read-State @('CurrentRun.TextLinesRecord.NotSaid', 'GameState.CompletedRunsCache', 'GameState.WorldUpgrades.WorldUpgradeAltRunDoor', 'GameState.Resources.PlantFMoly')
    $ok = @((Check (@($refusals | Where-Object { !$_.refused }).Count -eq 0) 'P3 all four refused'),
        (Check ($logText -cmatch 'CurrentRun.TextLinesRecord.NotSaid=true exceeds GameState.TextLinesRecord.NotSaid=nil' -and $logText -cmatch 'derived from RunHistory' -and
            $logText -cmatch 'WorldUpgradeAltRunDoor without WorldUpgradesAdded' -and $logText -cmatch 'resource NotAResource is not a stock name') 'P3 each refusal names the stock invariant'),
        (Check (Same $before $after) "P3 nothing changed (PlantFMoly $($before['GameState.Resources.PlantFMoly']) -> $($after['GameState.Resources.PlantFMoly']))")) -notcontains $false
    Row 'P3' 'P2 state (live room)' 'trio state set <writes breaking run/lifetime records, derived caches, AddWorldUpgrade, stock names>' (($refusals | ForEach-Object { "$($_.set): refused=$($_.refused)" }) -join '; ') $ok

    # ---- P4 ---------------------------------------------------------------------
    Note "`n## P4 live writes and the wait conditions that read them"
    $null = Trio @('state', 'set', 'GameState.TextLinesRecord.HecateAboutHermes01=true', 'GameState.Resources.PlantFMoly=3',
        'GameState.WorldUpgradesViewed.WorldUpgradeAltRunDoor=true', 'GameState.WorldUpgradesAdded.WorldUpgradeAltRunDoor=true',
        'GameState.WorldUpgrades.WorldUpgradeAltRunDoor=true', 'CurrentRun.RemainingClockworkGoals=0')
    $w = @(
        (Trio @('wait', 'textline=HecateAboutHermes01', '--timeout', '5')),
        (Trio @('wait', 'upgrade=WorldUpgradeAltRunDoor', '--timeout', '5')),
        (Trio @('wait', 'resource', '1', 'PlantFMoly', '>=', '3', '--timeout', '5')),
        (Trio @('wait', 'field', 'CurrentRun.RemainingClockworkGoals', '==', '0', '--timeout', '5')),
        (Trio @('wait', 'map=F_Opening01', '--timeout', '5')),
        (Trio @('wait', 'credits=none', '--timeout', '5')),
        (Trio @('wait', 'vote=idle', '--timeout', '5')))
    $ok = Check (@($w | Where-Object { !$_.met }).Count -eq 0) 'P4 every condition met'
    Row 'P4' 'P2 state' 'trio state set (6 writes) then trio wait textline/upgrade/resource/field/map/credits/vote' (($w | ForEach-Object { "$($_.condition)->$($_.value) ($($_.ms) ms)" }) -join '; ') $ok

    # ---- P5 ---------------------------------------------------------------------
    Note "`n## P5 state dump against P2"
    $file = Join-Path $Out 'P3x-dump.lua'
    $d = Trio @('state', 'dump', 'P3x', '--base', 'P2', '--out', $file, '--force')
    $text = [IO.File]::ReadAllText($file)
    $ok = @((Check ($text -cmatch 'base = "P2"' -and $text -cmatch 'HecateAboutHermes01 = true' -and $text -cmatch 'WorldUpgradeAltRunDoor = true') 'P5 the dump has the new fields'),
        (Check ($text -cnotmatch 'ApolloFirstPickUp' -and $text -cnotmatch 'PlantFMoly' -and $text -cnotmatch 'CompletedRunsCache') 'P5 base fields, resources and derived caches are not repeated'),
        (Check ($text -cnotmatch 'Cosmetic_' -and $text -cnotmatch 'BiomeStateChangeCount' -and $text -cnotmatch 'no cold-boot baseline') 'P5 stock cold-boot defaults (automatic unlocks, RunStateInit tables) are not repeated')) -notcontains $false
    Row 'P5' 'P2 + P4 writes' 'trio state dump P3x --base P2' ("$($d.state); " + (($text -split "`n" | Where-Object { $_ -cmatch '= true|base' }) -join ' ').Trim()) $ok
} finally {
    Save-Rows
    if (!$NoRecord) { $null = Trio @('record', 'stop') -Soft }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
