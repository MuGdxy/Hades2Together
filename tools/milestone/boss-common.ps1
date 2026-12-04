# Guardian pre-state helpers shared by the live scripts (live-boss.ps1,
# live-perseat.ps1): CLI only (D035), every step a retail Damage over a line,
# a retail Kill of a stage's spawns, or the kill of the other band members.
# Needs Trio and Note (live-common.ps1); $g = { boss, line }.

function Unit-Text($u) { if (!$u) { return 'none' }; return "$($u.name)#$($u.id) hp=$($u.hp)/$($u.maxHp) stage=$($u.stage)/$($u.stages) end=$($u.end) phase=$($u.phase)/$($u.phases) inv=$($u.invulnerable) dead=$($u.dead) spawned=$($u.spawnedEncounter):$($u.spawnedAlive)" }
function Main-Unit($rb, [string]$Name) { return @($rb.server.units | Where-Object { $_.name -ceq $Name }) | Select-Object -First 1 }

function Clear-BossCutsceneBarrier {
    $cs = Trio @('cutscene', 'status') -Soft
    if (!$cs) { return }
    $line = @($cs.rows | Where-Object { $_ -cmatch 'cutsceneBarrier active=true ' })[0]
    if ($line -and $line -cmatch 'id=(\d+) ' -and $line -cmatch 'watching=([0-9,]+)' -and $line -cmatch ' cue=none\b') {
        $cid = if ($line -cmatch 'id=(\d+) ') { $Matches[1] } else { $null }
        $watching = if ($line -cmatch 'watching=([0-9,]+)') { $Matches[1] } else { '' }
        foreach ($seat in ($watching -split ',')) {
            if ($seat -cmatch '\A[1-9]\d*\z') {
                $args = if ($cid) { @('cutscene', 'done', $seat, $cid) } else { @('cutscene', 'done', $seat) }
                $null = Trio $args -Soft
            }
        }
    }
}

# Start of a guardian room: the encounter running (stage >= 1), no dialogue playing.
function Wait-Fight($g) {
    $until = [DateTime]::UtcNow.AddSeconds(90)
    do {
        Clear-BossCutsceneBarrier
        $rb = Trio @('boss', 'status', '--unit', $g.boss) -Soft
        $u = if ($rb) { Main-Unit $rb $g.boss } else { $null }
        if ($u -and $u.stage -cmatch '\A\d+\z' -and [int]$u.stage -ge 1) { break }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $until)
    $null = Trio @('wait', 'boss', 'stage', '>=', '1', '--unit', $g.boss, '--timeout', '15')
    $null = Trio @('wait', 'dialogue=idle', '--timeout', '60') -Soft
    Clear-BossCutsceneBarrier
    $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
}

# Pre-state builder (CLI only, D035): push the guardian to its last stage, the
# one that ends at 0 HP. Every step is a retail Damage over a line, a retail
# Kill of a stage's spawns, or the kill of the other band members (Scylla's
# "wait for all dead" stage); the stage changes are the retail scripts'.
function Push-LastStage($g) {
    for ($i = 0; $i -lt 16; $i++) {
        Clear-BossCutsceneBarrier
        $rb = Trio @('boss', 'status', '--unit', $g.boss)
        $u = Main-Unit $rb $g.boss
        $end = [string]$u.end
        $last = $end -ceq 'health:0' -and !($u.phases -cmatch '\A\d+\z' -and [int]$u.phase -lt [int]$u.phases)
        if ($last -and $u.invulnerable -ceq 'none') { Note "last stage reached: $(Unit-Text $u)"; return $u }
        if ($last) {
            # The last stage's TransitionFunction (BossStageTransition) is still running: wait until hittable.
            $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($end -cmatch '\Aspawned:' -and $u.reachedEnd -cne 'true') {
            # A summon stage keeps the guardian invulnerable until its spawned encounter completes.
            $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40')
            Clear-BossCutsceneBarrier
            $null = Trio @('wait', 'boss', 'stage', '>', "$($u.stage)", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        $stage = [int]$u.stage
        if ($end -cmatch '\Arequirements:') {
            # Scylla's "wait for all dead" stage keeps her invulnerable: kill the other band members (retail Damage).
            $all = Trio @('boss', 'status', '--unit', 'all')
            foreach ($other in @($all.server.units | Where-Object { $_.name -cne $g.boss -and $_.dead -cne 'true' })) { $null = Trio @('boss', 'kill', '--unit', $other.id) -Soft }
            Clear-BossCutsceneBarrier
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($u.invulnerable -cne 'none' -or $u.reachedEnd -ceq 'true') {
            # A transition is running (StagedAI): wait until the guardian is hittable again or the stage moved.
            Clear-BossCutsceneBarrier
            $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($end -cmatch '\Ahealth:') {
            $phaseArgs = @('boss', 'phase', "$($stage + 1)", '--timeout', '30')
            # The band's first line is each member's own (Scylla --unit all); later lines are the main guardian's.
            if ($g.line -and $stage -eq 1) { $phaseArgs += @('--unit', $g.line) } else { $phaseArgs += @('--unit', $g.boss) }
            $null = Trio $phaseArgs
        } elseif ($end -cmatch '\Aspawned:') {
            $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40')
        } else {
            # A group line (Scylla's band) or no end: the retail moves on by itself.
            Clear-BossCutsceneBarrier
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
        }
    }
    throw "Push-LastStage: $($g.boss) not at its last stage after 16 steps"
}

