# Offline test of the trio milestone CLI (tools/trio/state.ps1 and the new
# trio wait conditions in tools/trio/wait.ps1, docs/milestone.md). No game: a
# canned responder stands in for the server probe's state channel
# (dual-state-control.txt -> dual-state-reply-<id>.txt); the Lua side of the
# channel is tests/milestone_state.lua.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$failures = New-Object Collections.Generic.List[string]
$responder = $null
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else {
        Write-Output "FAIL $What"; $failures.Add($What)
        if ($responder) { Write-Output (Get-FakeResponderReport $responder $profile) }
    }
}
function Fails([scriptblock]$Block, [string]$Pattern) {
    try { & $Block; [Console]::Out.WriteLine("  (no error; expected /$Pattern/)"); return $false } catch {
        if ($_.Exception.Message -match $Pattern) { return $true }
        [Console]::Out.WriteLine("  (other error: $($_.Exception.Message); expected /$Pattern/)"); return $false
    }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-milestone-" + [guid]::NewGuid().ToString('N'))
$package = "$store\package"
$profile = "$package\server\profile\Hades2Together"
$null = New-Item -ItemType Directory -Force $profile
[IO.File]::WriteAllText("$package\trio.json", (@{ Root = $package } | ConvertTo-Json))
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_REPO = $repo
. "$repo/tools/trio/trio.ps1"

. "$repo/tests/lib/fake_responder.ps1"

# The canned server: answers get from fake-state.json (missing = nil), applies
# set to it, refuses writes to paths containing Bad, acknowledges apply, writes
# dump files and answers forget. GameState.TextLinesRecord.Late is the state
# that changes while a wait polls: the first get of it answers nil and then
# records it as true, as another writer's set would (the change is tied to the
# poll, not to a clock).
$responder = Start-FakeResponder $profile {
    param($Rest, $profile)
    $statePath = "$profile\fake-state.json"
    $op, $args2 = $Rest -split ' ', 2
    $words = @(if ($args2) { $args2 -split ' ' })
    $state = @{}
    if (Test-Path -LiteralPath $statePath) { ([IO.File]::ReadAllText($statePath) | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = [string]$_.Value } }
    $save = { [IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json)) }
    switch ($op) {
        'get' {
            $out = @("ok get $($words.Count) tick=1") + @($words | ForEach-Object { "  $_=" + $(if ($state.ContainsKey($_)) { $state[$_] } else { 'nil' }) })
            if ($words -ccontains 'GameState.TextLinesRecord.Late' -and !$state.ContainsKey('GameState.TextLinesRecord.Late')) {
                $state['GameState.TextLinesRecord.Late'] = 'true'; & $save
            }
            return $out
        }
        'set' {
            if (@($words | Where-Object { $_ -match 'Bad' }).Count) { return @('failed rejected 1 writes: 1 violations tick=1', '  GameState.Bad: not allowed') }
            foreach ($w in $words) { $k, $v = $w -split '=', 2; $state[$k] = $v }
            & $save
            return @("ok set writes=$($words.Count) tick=1")
        }
        'apply' {
            if (Test-Path -LiteralPath "$profile\milestone\presets\$($words[0]).lua") { return @("ok apply writes=3 preset=$($words[0]) extra=$($words.Count - 1) tick=1") }
            return @("failed no preset $($words[0]) tick=1")
        }
        'dump' {
            [IO.File]::WriteAllText("$profile\milestone\dumps\$($words[0]).lua", "return { base = `"P1`" } -- $($words -join ' ')`n")
            return @("ok dump name=$($words[0]) bytes=10 dropped=0 tick=1")
        }
        'forget' { return @("ok forget $($words[0]) inMemory=true tick=1") }
    }
    return @("failed unknown $op tick=1")
}

try {
    Wait-FakeResponder $responder $profile
    $info = Get-TrioInfo
    [IO.File]::WriteAllText("$profile\fake-state.json", (@{ 'GameState.TextLinesRecord.ApolloFirstPickUp' = 'true'; 'map' = 'F_Combat01';
        'GameState.Resources.PlantFMoly' = '3'; 'GameState.WorldUpgrades.WorldUpgradeAltRunDoor' = 'true' } | ConvertTo-Json))

    # Transport: one command, one reply, the reply file removed.
    $r = Invoke-TrioState $info 'get map GameState.TextLinesRecord.Nope'
    Check ($r.ok -and $r.rows.Count -eq 2) "state get round trip ($($r.header))"
    $values = ConvertFrom-TrioStateRows $r.rows
    Check ($values['map'] -ceq 'F_Combat01' -and $values['GameState.TextLinesRecord.Nope'] -ceq 'nil') 'get rows parsed (missing = nil)'
    Check (@(Get-ChildItem $profile -Filter 'dual-state-reply-*').Count -eq 0) 'reply files are consumed'

    # trio state get/set.
    $got = Invoke-TrioAction @('state', 'get', 'GameState.Resources.PlantFMoly')
    Check ($got.values['GameState.Resources.PlantFMoly'] -ceq '3') 'trio state get'
    $set = Invoke-TrioAction @('state', 'set', 'GameState.TextLinesRecord.HecateFirstMeeting=true', 'GameState.Resources.PlantFMoly=5')
    Check ($set.state -match '\Aok set writes=2') "trio state set ($($set.state))"
    Check (Fails { Invoke-TrioAction @('state', 'set', 'GameState.Bad=1') } 'rejected.*GameState.Bad: not allowed') 'a rejected set throws with the server reasons'
    Check (Fails { Invoke-TrioAction @('state', 'set', 'MapState.X=1') } 'Bad assignment') 'only GameState / CurrentRun paths'
    Check (Fails { Invoke-TrioAction @('state', 'set') } 'Use trio state') 'set needs writes'

    # trio state apply: presets copied to the server first.
    $applied = Invoke-TrioAction @('state', 'apply', 'P2', '--set', 'GameState.Resources.PlantFMoly=1')
    Check ($applied.state -match 'preset=P2 extra=1') "trio state apply ($($applied.state))"
    Check ((Test-Path "$profile\milestone\presets\P1-pre.lua") -and (Test-Path "$profile\milestone\checkpoints")) 'presets synced and milestone directories made'
    Check (@($applied.presets) -ccontains 'P2a') 'every preset file is copied'
    Check (Fails { Invoke-TrioAction @('state', 'apply', 'P2', '--set', 'oops') } 'Bad --set') 'bad --set refused before sending'

    # trio state dump: the server's dump file copied to --out; existing files need --force.
    $out = "$store\P3x.lua"
    $dump = Invoke-TrioAction @('state', 'dump', 'P3x', '--base', 'P1', '--run', '--path', 'GameState.Resources', '--out', $out)
    Check ((Test-Path $out) -and ([IO.File]::ReadAllText($out) -match 'P3x base=P1 run path=GameState.Resources')) "dump options reach the server and the file is copied ($($dump.state))"
    Check (Fails { Invoke-TrioAction @('state', 'dump', 'P3x', '--out', $out) } 'exists') 'dump does not overwrite without --force'
    $null = Invoke-TrioAction @('state', 'dump', 'P3x', '--out', $out, '--force')
    Check ($true) 'dump --force overwrites'
    Check (Fails { Invoke-TrioAction @('state', 'dump', 'P2') } 'exists') 'dump into tools/milestone/presets refuses an existing preset'

    # Comparisons.
    Check ((Test-TrioCompare 'nil' '>=' '0') -and !(Test-TrioCompare 'nil' '>=' '1')) 'missing count = 0 for >='
    Check ((Test-TrioCompare '3' '>=' '3') -and !(Test-TrioCompare '2' '>' '3') -and (Test-TrioCompare '2.5' '<' '3')) 'numeric comparisons'
    Check ((Test-TrioCompare 'nil' '==' 'nil') -and (Test-TrioCompare 'Hub_Main' '!=' 'F_Combat01') -and !(Test-TrioCompare 'a' '>' 'b')) 'text comparisons'

    # trio wait: milestone conditions.
    $w = Invoke-TrioAction @('wait', 'textline=ApolloFirstPickUp', '--timeout', '5')
    Check ($w.met -and $w.value -ceq 'TextLinesRecord.ApolloFirstPickUp=true') "wait textline ($($w.value))"
    $w = Invoke-TrioAction @('wait', 'upgrade=WorldUpgradeAltRunDoor', '--timeout', '5')
    Check ($w.met) 'wait upgrade'
    $w = Invoke-TrioAction @('wait', 'map=F_Combat01', '--timeout', '5')
    Check ($w.met -and $w.value -ceq 'map=F_Combat01') 'wait map'
    $w = Invoke-TrioAction @('wait', 'resource', '1', 'PlantFMoly', '>=', '1', '--timeout', '5')
    Check ($w.met -and $w.value -ceq 'seat1 PlantFMoly=5') "wait resource seat 1 ($($w.value))"
    $w = Invoke-TrioAction @('wait', 'field', 'GameState.TextLinesRecord.HecateFirstMeeting', '==', 'true', '--timeout', '5')
    Check ($w.met) 'wait field'
    Check (Fails { Invoke-TrioAction @('wait', 'resource', '2', 'PlantFMoly', '>=', '1') } 'seat 2 has no wallet yet') 'seat 2 wallets are refused until perseat'
    Check (Fails { Invoke-TrioAction @('wait', 'dialogue=talking') } 'Use trio wait') 'dialogue values are checked'
    Check (Fails { Invoke-TrioAction @('wait', 'field', 'GameState.X', '~', '1') } 'Use trio wait') 'comparison operators are checked'
    # A condition that becomes true while waiting (the responder records it after the first poll),
    # and a timeout with the last readback.
    $w = Invoke-TrioAction @('wait', 'textline=Late', '--timeout', '60')
    Check ($w.met -and $w.polls -eq 2) "wait polls until the state changes ($($w.ms) ms, $($w.polls) polls)"
    Check (Fails { Invoke-TrioAction @('wait', 'textline=Never', '--timeout', '0.5') } 'timed out after 0.5 s; last=TextLinesRecord.Never=nil') 'a timeout reports the last readback'

    # Read-DualText (D079): missing = no data ($null); a file held past the guard is a read failure (throws),
    # not "no data"; once released it reads.
    Check ($null -eq (Read-DualText "$profile\no-such-file.txt")) 'Read-DualText: a missing file is no data'
    [IO.File]::WriteAllText("$profile\held.txt", "held text`n")
    $savedGuard = $script:DualReadGuardSeconds
    $script:DualReadGuardSeconds = 0.3
    $holder = [IO.File]::Open("$profile\held.txt", [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { Check (Fails { Read-DualText "$profile\held.txt" } 'still unreadable after 0.3 s') 'Read-DualText: a file held past the guard throws' }
    finally { $holder.Dispose(); $script:DualReadGuardSeconds = $savedGuard }
    Check ((Read-DualText "$profile\held.txt") -ceq 'held text') 'Read-DualText: readable once released'

    # Checkpoint files: list (files + memory) and delete (file + server memory).
    $null = New-Item -ItemType Directory -Force "$profile\milestone\checkpoints"
    [IO.File]::WriteAllText("$profile\milestone\checkpoints\cpA.h2tcp", "h2t-graph 1`n1`n")
    [IO.File]::WriteAllText("$profile\dual-reset-status.txt", "idle checkpoints=cpA:F_Combat01:start,cpB:G_Intro:start entry=none captures=0 resets=0 error=none`n")
    $list = Invoke-TrioAction @('checkpoint', 'list')
    Check (@($list.files).Count -eq 1 -and $list.files[0].name -ceq 'cpA' -and $list.memory -match 'cpB:G_Intro') 'checkpoint list: files and memory'
    $forgot = Invoke-TrioAction @('checkpoint', 'forget', 'cpA')
    Check ($forgot.file -and (Test-Path "$profile\milestone\checkpoints\cpA.h2tcp") -and $forgot.server -match 'forget cpA') 'checkpoint forget keeps the file'
    $del = Invoke-TrioAction @('checkpoint', 'delete', 'cpA')
    Check ($del.file -and !(Test-Path "$profile\milestone\checkpoints\cpA.h2tcp") -and $del.server -match 'forget cpA') 'checkpoint delete removes the file and the memory copy'
    Check (Fails { Invoke-TrioAction @('checkpoint', 'save', 'new') } 'Use trio checkpoint') 'new is not a checkpoint name'

    # reset new: options are checked before anything is sent.
    Check (Fails { Invoke-TrioAction @('reset', 'new') } 'Use trio reset new') 'reset new needs a map'
    Check (Fails { Invoke-TrioAction @('reset', 'new', 'F_Opening01', '--set', 'X=1') } 'Bad --set') 'reset new checks --set'
    Check (Fails { Invoke-TrioAction @('reset', 'new', 'F_Opening01', '--preset', 'a/b') } 'Bad preset name') 'reset new checks the preset name'
    Check (Fails { Invoke-TrioAction @('reset', 'new', 'F_Opening01', '--preset', 'P1') } 'not running') 'reset new needs the running trio'
} catch {
    Write-Output "FAIL $($_.Exception.Message)"; $failures.Add($_.Exception.Message)
    if ($responder) { Write-Output (Get-FakeResponderReport $responder $profile) }
} finally {
    Stop-FakeResponder $responder $profile
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'trio_milestone ok'


