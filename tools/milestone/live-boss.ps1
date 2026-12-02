# M0 S2 guardians on the resident trio (docs/milestone.md section 7,
# docs/research/milestone-transitions.md T2/S2 2.7-2.12, G8/G9). Per guardian,
# each edge is pre-state (preset / checkpoint / CLI, D035) -> one action ->
# post-state read back on the server and both guests (D038/D053):
# reset new derives the night's biome position (EnteredBiomes F 1, G 2, H 3, I 4, BiomesReached
# of the biomes before; tools/dual/night.lua Night.forNew walks the night): with EnteredBiomes 0 the retail
# boss-difficulty check (ShrineLogic.lua:939-963) would turn the Vow-of-Pain (EM) guardian on.
#   enter    pre: reset new <PreBoss> --preset P2           action: trio enter <Boss> (stock door)
#            post: the encounter starts, both guests follow and see the guardian; checkpoint saved to file
#   direct   reset new <Boss> --preset P2 compared with the door entry (G17)
#   line     pre: checkpoint, stage 1, full health           action: boss phase 2 (retail Damage over the first line)
#            post: the retail stage 2 (transition, summons / invulnerability), guests agree on the health
#   kill     pre: checkpoint, CLI pushes to the last stage    action: boss kill (lethal retail Damage)
#            post: dead, encounter completed, GameState records, drop, exits; Chronos: run-clear screen
#   runclear (Chronos) pre: the kill's post-state, screen open   action: screen close runclear
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner boss --expect 40m --cmd "& .\tools\milestone\live-boss.ps1 -Out <dir> [-Only F,G]"
param([string]$Out = "$env:TEMP\h2t-boss", [string[]]$Only = @('F', 'G', 'H', 'I'), [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"

$guardians = [ordered]@{
    F = @{ biomes = 1; map = 'F_Boss01'; pre = 'F_PreBoss01'; boss = 'Hecate'; encounter = 'BossHecate01'; drop = 'MixerFBossDrop'; resource = 'MixerFBoss'; cp = 'bossF'; line = '' }
    G = @{ biomes = 2; map = 'G_Boss01'; pre = 'G_PreBoss01'; boss = 'Scylla'; encounter = 'BossScylla01'; drop = 'MixerGBossDrop'; resource = 'MixerGBoss'; cp = 'bossG'; line = 'all' }
    H = @{ biomes = 3; map = 'H_Boss01'; pre = 'H_PreBoss01'; boss = 'InfestedCerberus'; encounter = 'BossInfestedCerberus01'; drop = 'MixerHBossDrop'; resource = 'MixerHBoss'; cp = 'bossH'; line = '' }
    I = @{ biomes = 4; map = 'I_Boss01'; pre = 'I_PreBoss01'; boss = 'Chronos'; encounter = 'BossChronos01'; drop = 'MixerIBossDrop'; resource = 'MixerIBoss'; cp = 'bossI'; line = ''; runclear = $true }
}

function Unit-Text($u) { if (!$u) { return 'none' }; return "$($u.name)#$($u.id) hp=$($u.hp)/$($u.maxHp) stage=$($u.stage)/$($u.stages) end=$($u.end) phase=$($u.phase)/$($u.phases) inv=$($u.invulnerable) dead=$($u.dead) spawned=$($u.spawnedEncounter):$($u.spawnedAlive)" }
function Guest-Text($rb) {
    return (@('guest1', 'guest2') | ForEach-Object { $g = $rb.guests.$_; "$_ match=$($g.match) puppets=$($g.puppets) errors=$($g.errors) " + (($g.units | ForEach-Object { "$($_.n)#$($_.id) hp=$($_.hp)/$($_.mhp) al=$($_.al) puppet=$($_.puppet)" }) -join ',') }) -join '; '
}
# The guests' view of a guardian (view-boss.txt, tools/trace/view-probe.lua): a puppet in each
# guest's view (live), the same hp, the same health segment (how many of the stage health lines
# the hp is at or below; the guest has the hp, not the server's stage field), and no View.update
# error since the guardian's first edge. Notes each check; returns whether all hold.
$script:guestErrors = @{}
function Reset-GuestErrors($rb) { foreach ($n in 'guest1', 'guest2') { $script:guestErrors[$n] = [int]("0" + $rb.guests.$n.errors) } }
function Health-Segment([string]$Lines, $Hp, $Max) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $frac = [double]::Parse([string]$Hp, $inv) / [double]::Parse([string]$Max, $inv)
    $t = @(([string]$Lines -split ',') | Where-Object { $_ -cmatch '\A\d+:[0-9.]+\z' } | ForEach-Object { [double]::Parse(($_ -split ':')[1], $inv) })
    return @($t | Where-Object { $frac -le $_ }).Count
}
function Guest-Check([string]$What, $rb, $u, [switch]$Dead) {
    $all = $true
    foreach ($n in 'guest1', 'guest2') {
        $gv = $rb.guests.$n
        $gu = @($gv.units | Where-Object { $_.id -ceq $u.id }) | Select-Object -First 1
        $errs = [int]("0" + $gv.errors) - [int]$script:guestErrors[$n]
        if ($Dead) {
            $ok = (!$gu -or $gu.al -ceq 'false') -and $errs -le 0
            $all = (Check $ok "$What $n`: guardian gone or not alive in the view, View.update errors +$errs, puppets=$($gv.puppets)") -and $all
            continue
        }
        $segS = Health-Segment $u.lines $u.hp $u.maxHp
        $segG = if ($gu) { Health-Segment $u.lines $gu.hp $gu.mhp } else { -1 }
        $ok = $gu -and $gu.puppet -cne 'none' -and [int]("0" + $gv.puppets) -gt 0 -and $gu.hp -ceq $u.hp -and $segG -eq $segS -and $errs -le 0
        $all = (Check $ok "$What $n`: puppet=$($gu.puppet) puppets=$($gv.puppets) hp=$($gu.hp)/$($gu.mhp) (server $($u.hp)) segment $segG (server $segS) View.update errors +$errs") -and $all
    }
    return $all
}

function Main-Unit($rb, [string]$Name) { return @($rb.server.units | Where-Object { $_.name -ceq $Name }) | Select-Object -First 1 }

# Start of a guardian room: the encounter running (stage >= 1), no dialogue playing.
function Wait-Fight($g) {
    $null = Trio @('wait', 'boss', 'stage', '>=', '1', '--unit', $g.boss, '--timeout', '90')
    $null = Trio @('wait', 'dialogue=idle', '--timeout', '60') -Soft
    $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
}

# Pre-state builder (CLI only, D035): push the guardian to its last stage, the
# one that ends at 0 HP. Every step is a retail Damage over a line, a retail
# Kill of a stage's spawns, or the kill of the other band members (Scylla's
# "wait for all dead" stage); the stage changes are the retail scripts'.
function Push-LastStage($g) {
    for ($i = 0; $i -lt 16; $i++) {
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
            $null = Trio @('wait', 'boss', 'stage', '>', "$($u.stage)", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        $stage = [int]$u.stage
        if ($end -cmatch '\Arequirements:') {
            # Scylla's "wait for all dead" stage keeps her invulnerable: kill the other band members (retail Damage).
            $all = Trio @('boss', 'status', '--unit', 'all')
            foreach ($other in @($all.server.units | Where-Object { $_.name -cne $g.boss -and $_.dead -cne 'true' })) { $null = Trio @('boss', 'kill', '--unit', $other.id) -Soft }
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($u.invulnerable -cne 'none' -or $u.reachedEnd -ceq 'true') {
            # A transition is running (StagedAI): wait until the guardian is hittable again or the stage moved.
            $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
            continue
        }
        if ($end -cmatch '\Ahealth:') {
            $phaseArgs = @('boss', 'phase', "$($stage + 1)")
            # The band's first line is each member's own (Scylla --unit all); later lines are the main guardian's.
            if ($g.line -and $stage -eq 1) { $phaseArgs += @('--unit', $g.line) } else { $phaseArgs += @('--unit', $g.boss) }
            $null = Trio $phaseArgs
        } elseif ($end -cmatch '\Aspawned:') {
            $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40')
        } else {
            # A group line (Scylla's band) or no end: the retail moves on by itself.
            $null = Trio @('wait', 'boss', 'stage', '>', "$stage", '--unit', $g.boss, '--timeout', '30') -Soft
        }
    }
    throw "Push-LastStage: $($g.boss) not at its last stage after 16 steps"
}

$tag = "boss-$($Only -join '')"
if (!$NoRecord) { $null = Trio @('record', 'start', $tag) }
try {
    $null = Trio @('godkeep', 'on')
    foreach ($key in $Only) {
        $g = $guardians[$key]
        Note "`n# $key $($g.map) $($g.boss)"

        # ---- enter: the stock door into the guardian room ----------------------------------------
        Note "`n## $key enter`npre: reset new $($g.pre) --preset P2; action: trio enter $($g.map) (stock LeaveRoom)"
        $null = Trio @('reset', 'new', $g.pre, '--preset', 'P2')
        $null = Trio @('wait', "guests=$($g.pre)", '--timeout', '60')
        $pos = Read-State @('CurrentRun.EnteredBiomes', 'CurrentRun.BiomesReached')
        $g.derived = "EnteredBiomes=$($pos['CurrentRun.EnteredBiomes']) BiomesReached=$($pos['CurrentRun.BiomesReached'])"
        $null = Check ($pos['CurrentRun.EnteredBiomes'] -ceq "$($g.biomes)") "$key pre: reset new derived the night position ($($g.derived))"
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('enter', $g.map)
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight $g
        $rb = Trio @('boss', 'status', '--unit', $g.boss, '--timeout', '5')
        $u = Main-Unit $rb $g.boss
        if (!$script:guestErrors.Count) { Reset-GuestErrors $rb }
        $v = Read-State @('map', 'CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.RunDepthCache', 'CurrentRun.BiomeDepthCache')
        $ok = @((Check ($u -and $u.stage -ceq '1' -and $u.dead -ceq 'false') "$key enter: $($g.boss) in stage 1 ($(Unit-Text $u))"),
            (Check ($v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq $g.encounter) "$key enter: encounter $($v['CurrentRun.CurrentRoom.Encounter.Name'])"),
            (Check ($rb.guestsMatch -eq $true) "$key enter: both guests show the guardian ($(Guest-Text $rb))"),
            (Guest-Check "$key enter" $rb $u)) -notcontains $false
        Row "$key enter" "reset new $($g.pre) --preset P2 (derived $($g.derived)), god all lock" "trio enter $($g.map) (stock door)" ("server encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) depth=$($v['CurrentRun.RunDepthCache'])/$($v['CurrentRun.BiomeDepthCache']) $(Unit-Text $u) lines=$($u.lines); $(Guest-Text $rb)") $ok
        $saved = Trio @('checkpoint', 'save', $g.cp)
        $null = Check ($saved.checkpoint -cmatch 'stored=file') "$key checkpoint $($g.cp) written to its file ($($saved.checkpoint))"
        $doorUnit = $u; $doorEnc = $v['CurrentRun.CurrentRoom.Encounter.Name']

        # ---- direct: reset new straight into the guardian room (G17) ------------------------------
        Note "`n## $key direct load`npre: cold boot --preset P2; action: reset new $($g.map)"
        $null = Trio @('reset', 'new', $g.map, '--preset', 'P2')
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight $g
        $rb = Trio @('boss', 'status', '--unit', $g.boss, '--timeout', '5')
        $d = Main-Unit $rb $g.boss
        $v = Read-State @('CurrentRun.CurrentRoom.Encounter.Name', 'CurrentRun.RunDepthCache', 'CurrentRun.BiomeDepthCache')
        $same = $d -and $doorUnit -and $d.maxHp -ceq $doorUnit.maxHp -and $d.lines -ceq $doorUnit.lines -and $v['CurrentRun.CurrentRoom.Encounter.Name'] -ceq $doorEnc
        $null = Check $same "$key direct: same guardian (maxHp, stage lines) and encounter as the door entry"
        Row "$key direct" 'cold boot --preset P2' "trio reset new $($g.map)" ("encounter=$($v['CurrentRun.CurrentRoom.Encounter.Name']) depth=$($v['CurrentRun.RunDepthCache'])/$($v['CurrentRun.BiomeDepthCache']) $(Unit-Text $d); door entry: encounter=$doorEnc maxHp=$($doorUnit.maxHp) lines=$($doorUnit.lines)") $same

        # ---- line: one retail Damage over the first line -------------------------------------------
        Note "`n## $key line`npre: checkpoint $($g.cp) (stage 1, full health), god kept; action: boss phase 2"
        $null = Trio @('reset', $g.cp)
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight $g
        $lineArgs = @('boss', 'phase', '2', '--unit', $(if ($g.line) { $g.line } else { $g.boss }), '--timeout', '30')
        $p = Trio $lineArgs -Soft
        if ($p) {
            $u = Main-Unit $p.after $g.boss
            $b = @($p.before | Where-Object { $_.name -ceq $g.boss }) | Select-Object -First 1
            $ok = @((Check ($u.stage -cmatch '\A\d+\z' -and [int]$u.stage -ge 2) "$key line: stage $($b.stage) -> $($u.stage) in $($p.stageMs) ms"),
                (Check ($p.after.guestsMatch -eq $true) "$key line: guests show the server health ($(Guest-Text $p.after))"),
                (Guest-Check "$key line" $p.after $u)) -notcontains $false
            Row "$key line" "checkpoint $($g.cp): $(Unit-Text $b)" ($lineArgs -join ' ') ("damage: $((@($p.damage) | ForEach-Object { "$($_.name) $($_.before)->$($_.after) stop=$($_.stop)" }) -join ', '); stage after $($p.stageMs) ms: $(Unit-Text $u); $(Guest-Text $p.after)") $ok
        } else { Row "$key line" "checkpoint $($g.cp)" ($lineArgs -join ' ') 'failed (see live.md)' $false; $script:failures += "$key line" }

        # ---- kill: lethal retail Damage in the last stage ------------------------------------------
        Note "`n## $key kill`npre: checkpoint $($g.cp), CLI pushes to the last stage; action: boss kill"
        $null = Trio @('reset', $g.cp)
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight $g
        $pre = Push-LastStage $g
        $res = Read-State @("GameState.Resources.$($g.resource)", "GameState.EncountersCompletedCache.$($g.encounter)", "CurrentRun.EnemyKills.$($g.boss)")
        $k = Trio @('boss', 'kill', '--unit', $g.boss, '--timeout', '20') -Soft
        if ($k) {
            # Chronos: ChronosKillPresentation opens the run-clear screen first; the encounter
            # completes after the screen closes (checked in the runclear edge).
            if ($g.runclear) { $null = Trio @('wait', 'boss', 'runClear', '==', 'true', '--timeout', '90') -Soft }
            else {
                $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', $g.boss, '--timeout', '90') -Soft
                $null = Trio @('wait', 'reward', '--timeout', '60') -Soft
            }
            $after = Trio @('boss', 'status', '--unit', $g.boss, '--timeout', '5')
            $u = Main-Unit $after $g.boss
            $list = Trio @('reward', 'list', '1') -Soft
            $rewards = (@($list.rows) -join '; ')
            $v = Read-State @("GameState.EncountersCompletedCache.$($g.encounter)", "CurrentRun.EncountersCompletedCache.$($g.encounter)",
                "CurrentRun.EnemyKills.$($g.boss)", "GameState.EnemyKills.$($g.boss)", 'CurrentRun.Cleared', 'CurrentRun.CurrentRoom.ExitsUnlocked')
            $kills = "$key kill: CurrentRun.EnemyKills.$($g.boss) $($res["CurrentRun.EnemyKills.$($g.boss)"]) -> $($v["CurrentRun.EnemyKills.$($g.boss)"])"
            $ok = @((Check ($u.dead -ceq 'true') "$key kill: $($g.boss) dead"),
                (Check ([int]("0" + ($v["CurrentRun.EnemyKills.$($g.boss)"] -replace 'nil', '0')) -gt [int]("0" + ($res["CurrentRun.EnemyKills.$($g.boss)"] -replace 'nil', '0'))) $kills),
                (Check ($after.guestsMatch -eq $true) "$key kill: guests show it dead ($(Guest-Text $after))"),
                (Guest-Check "$key kill" $after $u -Dead)) -notcontains $false
            if ($g.runclear) {
                $ok = @((Check ($v['CurrentRun.Cleared'] -ceq 'true') "$key kill: CurrentRun.Cleared (RecordRunCleared)"),
                    (Check ($after.server.screen.runClear -ceq 'true') "$key kill: run-clear screen open"), $ok) -notcontains $false
            } else {
                $ok = @((Check ($after.server.room.completed -ceq 'true') "$key kill: encounter completed"),
                    (Check ([int]("0" + ($v["GameState.EncountersCompletedCache.$($g.encounter)"] -replace 'nil', '0')) -gt [int]("0" + ($res["GameState.EncountersCompletedCache.$($g.encounter)"] -replace 'nil', '0'))) "$key kill: GameState.EncountersCompletedCache.$($g.encounter) $($res["GameState.EncountersCompletedCache.$($g.encounter)"]) -> $($v["GameState.EncountersCompletedCache.$($g.encounter)"])"),
                    (Check ($rewards -cmatch $g.drop) "$key kill: $($g.drop) in the room ($rewards)"), $ok) -notcontains $false
            }
            Row "$key kill" "checkpoint $($g.cp) + CLI pushes: $(Unit-Text $pre); records $(($res.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')" "boss kill --unit $($g.boss)" ("$(Unit-Text $u); room completed=$($after.server.room.completed) exitsUnlocked=$($after.server.room.exitsUnlocked) cleared=$($after.server.room.cleared); " +
                "$(($v.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '); rewards [$rewards]; screen runClear=$($after.server.screen.runClear); $(Guest-Text $after)") $ok

            if ($g.runclear) {
                # ---- runclear: the server's run-clear screen (D061-2 per-seat screens are a gap) -----
                Note "`n## $key runclear`npre: the kill's post-state, run-clear screen open; action: screen close runclear"
                $c = Trio @('screen', 'close', 'runclear', '--timeout', '15') -Soft
                $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', $g.boss, '--timeout', '60') -Soft
                $null = Trio @('wait', 'reward', '--timeout', '60') -Soft
                $room = (Trio @('boss', 'status', '--unit', $g.boss, '--timeout', '2')).server.room
                $list = Trio @('reward', 'list', '1') -Soft
                $rewards = (@($list.rows) -join '; ')
                $v = Read-State @('CurrentRun.Cleared', 'GameState.ClearedRunsCache', 'GameState.ClearedUnderworldRunsCache', 'CurrentRun.CurrentRoom.ExitsUnlocked',
                    "GameState.EncountersCompletedCache.$($g.encounter)", "CurrentRun.EncountersCompletedCache.$($g.encounter)")
                $ok = @((Check ($c -and $c.after.runClear -ceq 'false') "$key runclear: screen closed ($($c.ms) ms)"),
                    (Check ($room.completed -ceq 'true') "$key runclear: encounter completed after the close"),
                    (Check ([int]("0" + ($v["GameState.EncountersCompletedCache.$($g.encounter)"] -replace 'nil', '0')) -gt [int]("0" + ($res["GameState.EncountersCompletedCache.$($g.encounter)"] -replace 'nil', '0'))) "$key runclear: GameState.EncountersCompletedCache.$($g.encounter) $($res["GameState.EncountersCompletedCache.$($g.encounter)"]) -> $($v["GameState.EncountersCompletedCache.$($g.encounter)"])"),
                    (Check ($rewards -cmatch $g.drop) "$key runclear: $($g.drop) in the room ($rewards)")) -notcontains $false
                Row "$key runclear" "run-clear screen open: $(if ($c) { $c.before | ConvertTo-Json -Compress } else { 'n/a' })" 'screen close runclear' ("after: $(if ($c) { $c.after | ConvertTo-Json -Compress } else { 'failed' }); guests' own screens: $(if ($c) { $c.guests | ConvertTo-Json -Compress } else { '' }); " +
                    "$(($v.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '); rewards [$rewards]") $ok
            }

            # ---- drop: what the guardian material does today (D058-3 needs one per seat) ------------
            $id = if ($rewards -cmatch "reward id=(\d+)[^;]*$($g.drop)") { $Matches[1] } elseif ($rewards -cmatch 'reward id=(\d+)') { $Matches[1] } else { $null }
            if ($id) {
                Note "`n## $key drop`npre: $($g.drop) in the room; action: reward take 1 $id"
                $before = Read-State @("GameState.Resources.$($g.resource)")
                $t = Trio @('reward', 'take', '1', $id) -Soft
                $null = Trio @('wait', 'resource', '1', $g.resource, '>', "$(if ($before["GameState.Resources.$($g.resource)"] -cmatch '\A\d+\z') { $before["GameState.Resources.$($g.resource)"] } else { 0 })", '--timeout', '20') -Soft
                $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
                $v = Read-State @("GameState.Resources.$($g.resource)", 'CurrentRun.CurrentRoom.ExitsUnlocked')
                $fp = Trio @('fingerprint')
                Row "$key drop" "$($g.drop) id=$id; seat 1 wallet $($g.resource)=$($before["GameState.Resources.$($g.resource)"])" "reward take 1 $id" ("seat 1 (GameState.Resources) $($g.resource)=$($v["GameState.Resources.$($g.resource)"]); exitsUnlocked=$($fp.server.exitsUnlocked); " +
                    'seat 2: no wallet and no share of the drop (D058-3 gap: one drop object, per-seat wallets are perseat)') ($v["GameState.Resources.$($g.resource)"] -ne $before["GameState.Resources.$($g.resource)"])
            }
        } else { Row "$key kill" "checkpoint $($g.cp) + CLI pushes: $(Unit-Text $pre)" "boss kill --unit $($g.boss)" 'failed (see live.md)' $false; $script:failures += "$key kill" }
    }
} finally {
    Save-Rows
    $null = Trio @('godkeep', 'off') -Soft
    if (!$NoRecord) { $null = Trio @('record', 'stop') -Soft }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
