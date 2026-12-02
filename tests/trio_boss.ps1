# Offline test of the trio guardian CLI (tools/trio/boss.ps1, `trio wait boss`,
# docs/milestone.md section 7). No game: a canned responder stands in for the server
# probe's state channel with a small guardian state machine (the retail stage
# change arrives a little after the damage, as StagedAI runs it), and a second
# job writes both guests' view-boss.txt from it. The Lua side is tests/boss.lua
# and tests/boss_stock.lua.
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}
function Fails([scriptblock]$Block, [string]$Pattern) {
    try { & $Block; return $false } catch { return $_.Exception.Message -match $Pattern }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-boss-" + [guid]::NewGuid().ToString('N'))
$package = "$store\package"
$profile = "$package\server\profile\Hades2Together"
foreach ($p in $profile, "$package\guest1\profile\Hades2Together", "$package\guest2\profile\Hades2Together") { $null = New-Item -ItemType Directory -Force $p }
[IO.File]::WriteAllText("$package\trio.json", (@{ Root = $package } | ConvertTo-Json))
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_REPO = $repo
. "$repo/tools/trio/trio.ps1"

# The canned guardian (fake-boss.json): stage, hp, max, dead, stageAt (the
# stage change lands 300 ms after the damage), spawns (alive), runClear.
$fake = "$profile\fake-boss.json"
function Set-Fake($Values) { [IO.File]::WriteAllText($fake, ($Values | ConvertTo-Json)) }
Set-Fake @{ stage = 1; next = 1; stageAt = 0; hp = 3000; max = 3000; dead = $false; spawns = 0; runClear = $false; closeAt = 0; frozen = $false }

$responder = Start-Job -ArgumentList $profile, $fake -ScriptBlock {
    param($profile, $fake)
    $control = "$profile\dual-state-control.txt"
    $lines = @{ 1 = 0.66; 3 = 0.33; 5 = 0 }
    $until = [DateTime]::UtcNow.AddSeconds(120)
    while ([DateTime]::UtcNow -lt $until) {
        if (Test-Path -LiteralPath $control) {
            try { Move-Item -LiteralPath $control -Destination "$control.taking" -Force } catch { Start-Sleep -Milliseconds 10; continue }
            foreach ($line in [IO.File]::ReadAllLines("$control.taking")) {
                $id, $rest = $line -split ' ', 2
                $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json
                $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                if ($s.next -ne $s.stage -and $now -ge $s.stageAt) { $s.stage = $s.next }
                if ($s.runClear -and $s.closeAt -gt 0 -and $now -ge $s.closeAt) { $s.runClear = $false }
                $end = if ($lines.ContainsKey([int]$s.stage)) { "health:$($lines[[int]$s.stage])" } else { 'spawned:HecateSpawns01' }
                $unitRow = { "  unit id=500 name=Hecate hp=$($s.hp) maxHp=$($s.max) pct=$($s.hp / $s.max) dead=$($s.dead.ToString().ToLower()) stage=$($s.stage) stages=5 end=$end reachedEnd=false inTransition=false invulnerable=none phase=none phases=none spawnedEncounter=HecateSpawns01 spawnedDone=$(($s.spawns -eq 0).ToString().ToLower()) spawnedAlive=$($s.spawns) lines=1:0.660,3:0.330,5:0" }
                $tail = { @(& $unitRow; "  room map=F_Boss01 encounter=BossHecate01 inProgress=true completed=$($s.dead.ToString().ToLower()) group=none completedCache=0/0 kills=0/0 exitsUnlocked=false cleared=false live=1"
                    "  screen runClear=$($s.runClear.ToString().ToLower()) keepOpen=true closeButton=77 waiter=true traitTray=false screens=none") }
                $out = @()
                switch -Regex ($rest) {
                    '\Aboss status' { $out = @('ok boss units=1 tick=1') + (& $tail) }
                    '\Aboss phase (\d+)' {
                        $k = [int]$Matches[1]
                        if ($k -ne $s.stage + 1) { $out = @("failed Hecate is in stage $($s.stage); phase $k crosses the line that ends stage $($k - 1) tick=1") + (& $tail) }
                        else {
                            $before = $s.hp; $s.hp = [Math]::Max(0, $s.max * $lines[[int]$s.stage] - 1); $s.next = $k; $s.stageAt = $now + 300
                            $out = @("ok boss phase $k units=1 attacker=none tick=1", "  damage id=500 name=Hecate before=$before after=$($s.hp) target=$($s.hp) calls=1 requested=1 stop=line dead=false stageBefore=$($s.stage) phaseBefore=none") + (& $tail)
                        }
                    }
                    '\Aboss hp (\d+)' { $s.hp = [int]$Matches[1]; $out = @('ok boss hp units=1 attacker=none tick=1', "  damage id=500 name=Hecate before=0 after=$($s.hp) target=$($s.hp) calls=1 requested=1 stop=reached dead=false stageBefore=$($s.stage) phaseBefore=none") + (& $tail) }
                    '\Aboss kill' { $s.hp = 0; $s.dead = $true; $out = @('ok boss kill  units=1 attacker=none tick=1', '  damage id=500 name=Hecate before=1 after=0 target=0 calls=1 requested=1 stop=dead dead=true stageBefore=5 phaseBefore=none') + (& $tail) }
                    '\Aboss spawns' {
                        $killed = [Math]::Min(2, $s.spawns); $s.spawns -= $killed
                        if ($s.spawns -eq 0) { $s.next = $s.stage + 1; $s.stageAt = $now + 200 }
                        $out = @("ok boss spawns killed=$killed tick=1", "  spawns id=500 encounter=HecateSpawns01 killed=$killed") + (& $tail)
                    }
                    '\Ascreen status' { $out = @('ok screen tick=1') + @((& $tail)[-1]) }
                    '\Ascreen close runclear' {
                        if (!$s.runClear) { $out = @('failed no run-clear screen open tick=1') + @((& $tail)[-1]) }
                        elseif ($s.openAt -gt $now) { $out = @('failed run-clear screen is not taking input yet (KeepOpen) tick=1') + @((& $tail)[-1]) }
                        else { $s.closeAt = $now + 200; $out = @('ok screen close runclear button=77 tick=1') + @((& $tail)[-1]) }
                    }
                    default { $out = @("failed unknown $rest tick=1") }
                }
                [IO.File]::WriteAllText($fake, ($s | ConvertTo-Json))
                [IO.File]::WriteAllText("$profile\dual-state-reply-$id.txt.tmp", ($out -join "`n") + "`n")
                Move-Item -LiteralPath "$profile\dual-state-reply-$id.txt.tmp" -Destination "$profile\dual-state-reply-$id.txt" -Force
            }
            Remove-Item -LiteralPath "$control.taking"
        }
        Start-Sleep -Milliseconds 10
    }
}
# Both guests' view of the guardian, from the canned state (guest2 stops updating while frozen).
$guests = Start-Job -ArgumentList $package, $fake -ScriptBlock {
    param($package, $fake)
    $until = [DateTime]::UtcNow.AddSeconds(120)
    while ([DateTime]::UtcNow -lt $until) {
        try { $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 20; continue }
        foreach ($g in 'guest1', 'guest2') {
            if ($g -ceq 'guest2' -and $s.frozen) { continue }
            $al = (!$s.dead).ToString().ToLower()
            [IO.File]::WriteAllText("$package\$g\profile\Hades2Together\view-boss.txt",
                "viewBoss tick=10 inst=7 room=F_Boss01 count=1 screens=none`nboss k=e500 id=500 n=Hecate hp=$($s.hp) mhp=$($s.max) al=$al puppet=9001`n")
        }
        Start-Sleep -Milliseconds 50
    }
}

try {
    $info = Get-TrioInfo
    $status = Invoke-TrioAction @('boss', 'status')
    Check ($status.server.ok -and $status.server.units[0].stage -ceq '1' -and $status.server.units[0].end -ceq 'health:0.66') "boss status rows parsed ($($status.server.reply))"
    Check ($status.guestsMatch -and $status.guests.guest1.units[0].puppet -ceq '9001') 'both guests show the server guardian'
    Check ($status.server.room.encounter -ceq 'BossHecate01' -and $status.server.screen.runClear -ceq 'false') 'room and screen rows'

    # phase: refused off-stage with the server's reason; then the stage change is polled.
    Check (Fails { Invoke-TrioAction @('boss', 'phase', '3') } 'refused: failed Hecate is in stage 1') 'phase from the wrong stage is refused with the reason'
    $phase = Invoke-TrioAction @('boss', 'phase', '2')
    Check ($phase.before[0].stage -ceq '1' -and $phase.after.server.units[0].stage -ceq '2') "phase 2: stage 1 -> 2 ($($phase.stageMs) ms)"
    Check ($phase.stageMs -ge 200 -and $phase.damage[0].stop -ceq 'line' -and $phase.damage[0].after -ceq '1979') 'phase waits for the retail stage change; damage row kept'
    Check ($phase.after.guestsMatch) 'guests match after the phase'
    Check ((Invoke-TrioAction @('wait', 'boss', 'stage', '>=', '2', '--timeout', '3')).met) 'wait boss stage >= 2'
    Check ((Invoke-TrioAction @('wait', 'boss', 'end', '==', 'spawned:HecateSpawns01', '--timeout', '3')).met) 'wait boss on a text field'
    Check ((Invoke-TrioAction @('wait', 'boss', 'encounter', '==', 'BossHecate01', '--timeout', '3')).met) 'wait boss falls back to the room row'
    Check (Fails { Invoke-TrioAction @('wait', 'boss', 'stage', '>=', '9', '--timeout', '0.5') } 'timed out after 0.5 s; last=stage=2') 'wait boss timeout reports the readback'
    Check (Fails { Invoke-TrioAction @('wait', 'boss', 'stage', '~', '1') } 'Use trio wait') 'wait boss checks the operator'

    # spawns: rounds of retail Kill until the spawned encounter is done (the stage moves on).
    $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json; $s.spawns = 5; [IO.File]::WriteAllText($fake, ($s | ConvertTo-Json))
    $sp = Invoke-TrioAction @('boss', 'spawns')
    Check ($sp.killed -eq 5 -and $sp.rounds -ge 3) "spawns killed every wave ($($sp.killed) in $($sp.rounds) rounds)"

    # A guest that does not follow: the readback says so after its timeout.
    $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json; $s.frozen = $true; [IO.File]::WriteAllText($fake, ($s | ConvertTo-Json))
    $hp = Invoke-TrioAction @('boss', 'hp', '1500', '--timeout', '1')
    Check (!$hp.after.guestsMatch -and $hp.after.guests.guest1.match -and !$hp.after.guests.guest2.match) 'a lagging guest is reported (guest2 only)'
    $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json; $s.frozen = $false; [IO.File]::WriteAllText($fake, ($s | ConvertTo-Json))

    # kill: polled until dead; a dead guardian matches a guest that shows it not alive.
    $kill = Invoke-TrioAction @('boss', 'kill')
    Check ($kill.after.server.units[0].dead -ceq 'true' -and $kill.after.server.room.completed -ceq 'true' -and $kill.after.guestsMatch) 'kill: dead, encounter completed, guests agree'

    # screen: close polls until the server's run-clear screen is gone.
    Check (Fails { Invoke-TrioAction @('screen', 'close', 'runclear') } 'no run-clear screen open') 'close without a screen is refused'
    # The screen takes input only 400 ms after it opened (its open presentation): close asks again until then.
    $s = [IO.File]::ReadAllText($fake) | ConvertFrom-Json; $s.runClear = $true
    $s | Add-Member -NotePropertyName openAt -NotePropertyValue ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 400) -Force
    [IO.File]::WriteAllText($fake, ($s | ConvertTo-Json))
    Check ((Invoke-TrioAction @('screen', 'status')).server.runClear -ceq 'true') 'screen status'
    $close = Invoke-TrioAction @('screen', 'close', 'runclear')
    Check ($close.before.runClear -ceq 'true' -and $close.after.runClear -ceq 'false' -and $close.ms -ge 150 -and $close.guests.guest1.screens -ceq 'none') "screen close runclear polled ($($close.ms) ms)"
    Check ($close.tries -gt 1) "close asked again while the screen was not taking input ($($close.tries) tries)"

    # Usage checks before anything is sent.
    Check (Fails { Invoke-TrioAction @('boss') } 'Use trio boss') 'boss needs a verb'
    Check (Fails { Invoke-TrioAction @('boss', 'hp', 'lots') } 'Use trio boss') 'hp target is checked'
    Check (Fails { Invoke-TrioAction @('boss', 'hp', '10%', '--seat', '3') } 'bad option') 'seat is 1 or 2'
    Check (Fails { Invoke-TrioAction @('boss', 'phase', 'x') } 'Use trio boss') 'phase needs a number'
    Check (Fails { Invoke-TrioAction @('screen', 'close') } 'Use trio screen') 'screen close needs runclear'
} finally {
    foreach ($job in $responder, $guests) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures.Count) { Write-Output "$($failures.Count) failure(s)"; exit 1 }
Write-Output 'trio_boss ok'
