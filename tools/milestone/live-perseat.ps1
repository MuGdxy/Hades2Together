# perseat live readbacks on the resident trio (docs/perseat.md). Every edge is
# pre-state (checkpoint / CLI, D035) -> one action -> post-state polled back on
# the server and both guests (D038/D053; guests per docs/testing.md rule 9).
#   take   pre: checkpoint bossF, CLI pushes Hecate to her last stage and kills her
#               (the material on the floor), wallet set 1 MixerFBoss N, wallet set 2 MixerFBoss M
#          action: reward take 1 <drop>   (retail UseConsumableItem in seat 1's context)
#          post: seat 1 N+1, seat 2 M (server `wallet`); guest 1 HUD shows N+1, guest 2 shows M
#   drop   (after p5use: per-seat pickup shares) pre: boss killed, both wallets read;
#          action: boss kill; post: both seats take their share, each wallet +1  [-Drop]
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner perseat --expect 20m --cmd "& .\tools\milestone\live-perseat.ps1 -Out <dir>"
param([string]$Out = "$env:TEMP\h2t-perseat", [int]$N = 3, [int]$M = 7, [switch]$Drop, [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"
$root = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" }
$package = "$root\package"

$g = @{ map = 'F_Boss01'; pre = 'F_PreBoss01'; boss = 'Hecate'; drop = 'MixerFBossDrop'; resource = 'MixerFBoss'; cp = 'bossF' }

# A file the game rewrites while we read it: shared read, retried.
function Read-Shared([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            if (!(Test-Path -LiteralPath $Path)) { return '' }
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            try { return (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
    }
    throw "cannot read $Path"
}
# One view-status line of a guest as key=value fields.
function Guest-Line([int]$Seat, [string]$Key) {
    $text = Read-Shared "$package\guest$Seat\profile\Hades2Together\view-status.txt"
    foreach ($line in ($text -split "\r?\n")) {
        if ($line.StartsWith("$Key ")) {
            $fields = [ordered]@{ raw = $line }
            foreach ($m in [regex]::Matches($line, '(\w+)=(\S*)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value }
            return $fields
        }
    }
    return [ordered]@{ raw = 'none' }
}
# Server wallets: seat -> { resource -> amount } from `trio wallet`.
function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=(\S+) walletDigest=(\S+) (.*)\z') {
            $w = @{ id = $Matches[2]; digest = $Matches[3]; walletDigest = $Matches[4]; text = $Matches[5] }
            foreach ($pair in ($Matches[5] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[[int]$Matches[1]] = $w
        } elseif ($row -cmatch '\Ainventory (.*)\z') { $out.inventory = $Matches[1] }
        elseif ($row -cmatch '\AseatPersonal ') { $out.line = $row }
    }
    return $out
}
function Amount($w, [int]$Seat, [string]$Name) { if ($w[$Seat] -and $w[$Seat].ContainsKey($Name)) { return $w[$Seat][$Name] } else { return 0 } }
# Polls the server wallets until $Test is true (D053), at most $Seconds; returns the last read.
function Wait-Wallets([scriptblock]$Test, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $w = Wallets
        if (& $Test $w) { return $w }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    Note "Wait-Wallets: timed out after $Seconds s"
    return $w
}
# Polls a guest's walletHud until the HUD shows $Amount of $Name (rule 9), at most $Seconds.
function Wait-Hud([int]$Seat, [string]$Name, [double]$Amount, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $h = Guest-Line $Seat 'walletHud'
        if ($h.wallet -and (",$($h.wallet)," -cmatch ",$Name=$([regex]::Escape(('{0:G10}' -f $Amount))),") -and $h.shown -ceq 'true') { return $h }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    Note "Wait-Hud: guest $Seat timed out ($($h.raw))"
    return $h
}
function Guard([int]$Seat) { return [int]("0" + (Guest-Line $Seat 'viewGuard').errors) }
function Puppets([int]$Seat) {
    $fp = Trio @('fingerprint')
    return "$($fp."guest$Seat".puppets)"
}

function Main-Unit($rb, [string]$Name) { return @($rb.server.units | Where-Object { $_.name -ceq $Name }) | Select-Object -First 1 }
function Wait-Fight {
    $null = Trio @('wait', 'boss', 'stage', '>=', '1', '--unit', $g.boss, '--timeout', '90')
    $null = Trio @('wait', 'dialogue=idle', '--timeout', '60') -Soft
    $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft
}
# Pre-state (CLI only, D035): Hecate's stages by retail Damage over each line, then her kill.
function Kill-Boss {
    for ($i = 0; $i -lt 16; $i++) {
        $u = Main-Unit (Trio @('boss', 'status', '--unit', $g.boss)) $g.boss
        $last = [string]$u.end -ceq 'health:0'
        if ($u.invulnerable -cne 'none' -or $u.reachedEnd -ceq 'true') {
            $null = Trio @('wait', 'boss', 'invulnerable', '==', 'none', '--unit', $g.boss, '--timeout', '30') -Soft; continue
        }
        if ($last) { break }
        if ([string]$u.end -cmatch '\Aspawned:') { $null = Trio @('boss', 'spawns', '--unit', $g.boss, '--timeout', '40'); continue }
        $null = Trio @('boss', 'phase', "$([int]$u.stage + 1)", '--unit', $g.boss)
    }
    $null = Trio @('boss', 'kill', '--unit', $g.boss, '--timeout', '20')
    $null = Trio @('wait', 'boss', 'completed', '==', 'true', '--unit', $g.boss, '--timeout', '90') -Soft
    $null = Trio @('wait', 'reward', '--timeout', '60') -Soft
    $list = Trio @('reward', 'list', '1')
    $rows = @($list.rows) -join '; '
    if ($rows -cmatch "reward id=(\d+)[^;]*$($g.drop)") { return $Matches[1] }
    throw "no $($g.drop) on the floor: $rows"
}
function Enter-Boss {
    $r = Trio @('reset', $g.cp) -Soft
    if (!$r) {
        Note "checkpoint $($g.cp) missing: reset new $($g.pre) --preset P2, enter $($g.map), save it"
        $null = Trio @('reset', 'new', $g.pre, '--preset', 'P2')
        $null = Trio @('wait', "guests=$($g.pre)", '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('enter', $g.map)
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight
        $null = Trio @('checkpoint', 'save', $g.cp)
    } else {
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Wait-Fight
    }
    $null = Trio @('god', 'all', 'lock')
}

$tag = 'perseat'
if (!$NoRecord) { $null = Trio @('record', 'start', $tag) }
try {
    $null = Trio @('godkeep', 'on')
    $null = Trio @('seatctx', 'status')

    # ---- take: one seat's pickup changes only its own wallet ------------------------------------
    Note "`n## take`npre: checkpoint $($g.cp), Hecate killed by CLI (drop on the floor), wallet set 1 $($g.resource) $N, wallet set 2 $($g.resource) $M; action: reward take 1 <drop>"
    Enter-Boss
    $dropId = Kill-Boss
    $null = Trio @('wallet', 'set', '1', $g.resource, "$N")
    $null = Trio @('wallet', 'set', '2', $g.resource, "$M")
    $before = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -eq $N -and (Amount $w 2 $g.resource) -eq $M } 10
    $h1 = Wait-Hud 1 $g.resource $N; $h2 = Wait-Hud 2 $g.resource $M
    $guard1, $guard2 = (Guard 1), (Guard 2)
    $pre = "drop id=$dropId; server seat1 $($g.resource)=$(Amount $before 1 $g.resource) seat2 $($g.resource)=$(Amount $before 2 $g.resource); " +
        "HUD guest1 [$($h1.wallet)] guest2 [$($h2.wallet)]"
    $null = Check ((Amount $before 1 $g.resource) -eq $N -and (Amount $before 2 $g.resource) -eq $M) "take pre: wallets N=$N, M=$M"
    $t = Trio @('reward', 'take', '1', $dropId)
    $after = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -ne $N } 20
    $a1 = Wait-Hud 1 $g.resource ($N + 1); $a2 = Wait-Hud 2 $g.resource $M
    $p1, $p2 = (Puppets 1), (Puppets 2)
    $d1, $d2 = ((Guard 1) - $guard1), ((Guard 2) - $guard2)
    $ok = @((Check ((Amount $after 1 $g.resource) -eq ($N + 1)) "take: server seat 1 $($g.resource) $N -> $(Amount $after 1 $g.resource)"),
        (Check ((Amount $after 2 $g.resource) -eq $M) "take: server seat 2 $($g.resource) stays $M (got $(Amount $after 2 $g.resource))"),
        (Check ($a1.shown -ceq 'true' -and ",$($a1.wallet)," -cmatch ",$($g.resource)=$($N + 1),") "take: guest 1 HUD shows $($g.resource)=$($N + 1) ($($a1.text))"),
        (Check ($a2.shown -ceq 'true' -and ",$($a2.wallet)," -cmatch ",$($g.resource)=$M,") "take: guest 2 HUD shows $($g.resource)=$M ($($a2.text))"),
        (Check ($a1.digest -ceq $after[1].walletDigest -and $a2.digest -ceq $after[2].walletDigest) "take: HUD digests = server wallet digests ($($a1.digest)/$($after[1].walletDigest), $($a2.digest)/$($after[2].walletDigest))"),
        (Check ([int]("0" + $p1) -gt 0 -and [int]("0" + $p2) -gt 0) "take: guests draw puppets ($p1, $p2)"),
        (Check ($d1 -le 0 -and $d2 -le 0) "take: viewGuard errors +$d1 / +$d2")) -notcontains $false
    Row 'take' $pre "reward take 1 $dropId ($($t.header))" ("server seat1 $($g.resource)=$(Amount $after 1 $g.resource) seat2=$(Amount $after 2 $g.resource) inventory=$($after.inventory); " +
        "guest1 walletHud v=$($a1.v) digest=$($a1.digest) [$($a1.wallet)]; guest2 walletHud v=$($a2.v) digest=$($a2.digest) [$($a2.wallet)]; puppets $p1/$p2; viewGuard +$d1/+$d2; $($after.line)") $ok

    if ($Drop) {
        # ---- drop: the boss material, one per seat (D058-3, needs p5use per-seat pickups) ------
        Note "`n## drop`npre: checkpoint $($g.cp), Hecate at her last stage, both wallets read; action: boss kill; then each seat takes its share"
        Enter-Boss
        $w0 = Wallets
        $id = Kill-Boss
        $null = Trio @('reward', 'take', '1', $id)
        $null = Trio @('reward', 'take', '2', $id) -Soft
        $w1 = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -gt (Amount $w0 1 $g.resource) -and (Amount $w 2 $g.resource) -gt (Amount $w0 2 $g.resource) } 20
        $ok = @((Check ((Amount $w1 1 $g.resource) -eq (Amount $w0 1 $g.resource) + 1) "drop: seat 1 +1"),
            (Check ((Amount $w1 2 $g.resource) -eq (Amount $w0 2 $g.resource) + 1) "drop: seat 2 +1")) -notcontains $false
        Row 'drop' "seat1 $(Amount $w0 1 $g.resource) seat2 $(Amount $w0 2 $g.resource)" 'boss kill; reward take 1/2' "seat1 $(Amount $w1 1 $g.resource) seat2 $(Amount $w1 2 $g.resource)" $ok
    }
} finally {
    Save-Rows
    $null = Trio @('godkeep', 'off') -Soft
    if (!$NoRecord) { $rec = Trio @('record', 'stop') -Soft; Note "record: $($rec | ConvertTo-Json -Compress -Depth 4)" }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
