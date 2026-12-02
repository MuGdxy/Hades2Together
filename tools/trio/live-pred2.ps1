# Test-only live readback of pred2 (seat configuration and input completion;
# docs/view-protocol.md "本席配置", docs/input.md "支持矩阵"/"短按").
# Run it inside the lock:
#   h2t.ps1 trio run --owner pred2 --expect 25m --cmd "& .\tools\trio\live-pred2.ps1 -Out <dir>"
# Every test is "pre-state (CLI) -> one action -> readback" (D035); waits are
# state polls (trio wait, D053). The whole run is recorded (D042).
#   setup     enter F_Combat01, barrier running, god all lock, env clear (no enemies)
#   base      no boons: seat 1 and seat 2 run the same input script (move, Attack2, Rush, Attack1)
#   speed     trait 2 add ChaosSpeedBlessing Rare (moves faster), guest 2 rebuilt -> same script
#   attack    trait 2 add ZeusWeaponBoon Epic (changes the attack) -> same script
#   swap      trait 2 remove ChaosSpeedBlessing -> same script
#   weapon    weapon 1 WeaponDagger (seat 1) -> same script on seat 1
#   tap       single-frame (0.01 s) Attack2 and Rush on seat 2 -> the authority's edge counters and fires
# Readbacks per phase: the guest's ownSeat (errP95, errMax, snap), ownActions (match, fires),
# ownConfig (match, weapon, traits), the server's inputEdges, and trio isolation deltas.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [string]$Label = 'pred2')
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$root = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" }
$package = "$root\package"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    Write-Host ("{0,-24} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
    return $text
}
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
function Read-Lines([string]$Path, [string[]]$Keys) {
    $out = [ordered]@{}
    $text = Read-Shared $Path
    foreach ($line in ($text -split "\r?\n")) {
        foreach ($key in $Keys) {
            if ($line.StartsWith("$key ")) {
                $fields = [ordered]@{}
                foreach ($m in [regex]::Matches($line, '(\w+)=(\S*)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value }
                $id = if ($fields.Contains('seat')) { "$key$($fields.seat)" } else { $key }
                $out[$id] = $fields
            }
        }
    }
    return $out
}
$results = [ordered]@{}
function Readback([string]$Phase, [int]$Seat) {
    $guest = Read-Lines "$package\guest$Seat\profile\Hades2Together\view-status.txt" @('ownSeat', 'ownActions', 'ownConfig', 'ownInput')
    $server = Read-Lines "$package\server\profile\Hades2Together\status.txt" @('inputEdges', 'ownConfig')
    $row = [ordered]@{
        seat = $Seat
        errP95 = $guest.ownSeat.errP95; errMax = $guest.ownSeat.errMax; errMedian = $guest.ownSeat.errMedian; samples = $guest.ownSeat.samples
        snap = $guest.ownSeat.snap; smooth = $guest.ownSeat.smooth
        actionMatch = $guest.ownActions.match; actionPresence = $guest.ownActions.presence; localFires = $guest.ownActions.local; authorityFires = $guest.ownActions.authority
        snaps = $guest.ownActions.snaps; padUnsupported = $guest.ownActions.padUnsupported; padTaps = $guest.ownActions.padTaps
        configMatch = $guest.ownConfig.match; configV = $guest.ownConfig.v; weapon = $guest.ownConfig.localWeapon
        localTraits = $guest.ownConfig.localTraits; authorityTraits = $guest.ownConfig.traits; excluded = $guest.ownConfig.excluded
        setupDropped = $guest.ownConfig.setupDropped; configErrors = $guest.ownConfig.errors
        inputEdges = $server["inputEdges$Seat"]
        raw = (((Read-Shared "$package\guest$Seat\profile\Hades2Together\view-status.txt") -split "\r?\n") -match '\A(own|gate|viewLocal)')
    }
    $results[$Phase] = $row
    [IO.File]::WriteAllText("$Out\readback-$Phase.json", ($row | ConvertTo-Json -Depth 4))
    Write-Host ("  {0}: seat={1} errP95={2} errMax={3} snap={4} match={5} fires local={6} auth={7} config={8} weapon={9} traits={10}" -f
        $Phase, $Seat, $row.errP95, $row.errMax, $row.snap, $row.actionMatch, $row.localFires, $row.authorityFires, $row.configMatch, $row.weapon, $row.localTraits)
}
# The same script for every phase: move right, Attack2, release, a dash
# (Rush: no native sampler yet, refused and counted), move left with
# Attack1, move down, stop.
$script = @('1,0,0,0.8', '0,0,Attack2,0.3', '0,0,0,0.4', '0,0,Rush,0.2', '-1,0,0,0.8', '0,0,Attack1,0.3', '0,0,0,0.4', '0,1,0,0.5', '0,-1,0,0.5', '0,0,0,0.3')
function Run-Script([string]$Phase, [int]$Seat) {
    $null = Step "$Phase-input$Seat" (@('input', "$Seat", 'script') + $script)
    $null = Step "$Phase-idle$Seat" @('wait', 'idle', "$Seat", '--timeout', '40')
    Readback "$Phase-seat$Seat" $Seat
}
$recording = $false
try {
    $null = Step 'status-before' @('status')
    $null = Step 'record-start' @('record', 'start', $Label); $recording = $true
    $null = Step 'enter' @('enter', $Map)
    $null = Step 'barrier' @('wait', 'barrier=running', '--timeout', '30')
    $null = Step 'god' @('god', 'all', 'lock')
    $null = Step 'clear' @('env', 'clear')
    $null = Step 'isolation-before' @('isolation')
    $null = Step 'config-base1' @('wait', 'config', '1', '--timeout', '20')
    $null = Step 'config-base2' @('wait', 'config', '2', '--timeout', '20')
    Run-Script 'base' 1
    Run-Script 'base' 2
    $null = Step 'speed-pre' @('trait', '2', 'add', 'ChaosSpeedBlessing', 'Rare')
    $null = Step 'speed-config' @('wait', 'config', '2', 'ChaosSpeedBlessing', '--timeout', '20')
    Run-Script 'speed' 2
    $null = Step 'attack-pre' @('trait', '2', 'add', 'ZeusWeaponBoon', 'Epic')
    $null = Step 'attack-config' @('wait', 'config', '2', 'ZeusWeaponBoon', '--timeout', '20')
    Run-Script 'attack' 2
    $null = Step 'swap-pre' @('trait', '2', 'remove', 'ChaosSpeedBlessing')
    $null = Step 'swap-config' @('wait', 'config', '2', '-ChaosSpeedBlessing', '--timeout', '20')
    Run-Script 'swap' 2
    $null = Step 'weapon-pre' @('weapon', '1', 'WeaponDagger')
    $null = Step 'weapon-config' @('wait', 'config', '1', 'WeaponDagger', '--timeout', '20')
    Run-Script 'weapon' 1
    # Short presses: 0.01 s, shorter than one 20 Hz sample period.
    $null = Step 'tap-input2' @('input', '2', 'script', '0,0,0,0.2', '0,0,Attack2,0.01', '0,0,0,0.6', '0,0,Rush,0.01', '0,0,0,0.6')
    $null = Step 'tap-idle2' @('wait', 'idle', '2', '--timeout', '30')
    Readback 'tap-seat2' 2
    $null = Step 'isolation-after' @('isolation')
    $null = Step 'status-after' @('status')
} finally {
    if ($recording) { try { $null = Step 'record-stop' @('record', 'stop') } catch { Write-Host "record stop failed: $_" } }
    [IO.File]::WriteAllText("$Out\results.json", ($results | ConvertTo-Json -Depth 5))
}
