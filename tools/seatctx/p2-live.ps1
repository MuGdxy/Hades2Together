# D047 P2 live readbacks on the resident trio (docs/seat-context.md §9.7, docs/trio.md).
# Run inside the lock, which reloads this checkout and resets to safe first:
#   .\tools\h2t.ps1 trio run --owner p2 --wait 900 --cmd "& .\tools\seatctx\p2-live.ps1 -Out <dir>"
#
# Every test is "pre-state (created by CLI or restored from a checkpoint) ->
# one action -> post-state readback" (D035). Waits poll state with a timeout
# (trio wait, D053); nothing sleeps a fixed time to advance the game.
#   T1 seat 1 claims an Apollo boon     pre: Apollo room, Apollo met this run (trio met), cleared by env clear (reward up)
#   T2 seat 2 claims a Zeus boon        pre: Zeus room, Zeus met this run, cleared by env clear (reward up)
#   T3 seat 2 carries it to a new room  pre: seat 2 holds Zeus; action: trio enter
#   T4 effects, one strike/hurt each    pre: checkpoint p2held (both seats hold their boon)
# Readbacks go to <Out>\live.md (each command and its JSON reply).
param([string]$Out = "$env:TEMP\h2t-p2-live", [string]$Label = 'p2')
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$log = Join-Path $Out 'live.md'
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText($log, "# P2 live $(Get-Date -Format s)`n", $utf8)
function Note([string]$Text) { [IO.File]::AppendAllText($log, "$Text`n", $utf8); Write-Host $Text }

function Trio([string[]]$Words) {
    # A failing trio command writes its error (Write-Error): keep it in the log.
    $ErrorActionPreference = 'Continue'
    $text = (& "$Repo\tools\h2t.ps1" trio @Words 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if (!$code -and $text -cmatch 'WriteErrorException') { $code = 1 }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($text.Trim())`n``````")
    if ($code) { throw "trio $($Words -join ' ') failed: $text" }
    try { return $text | ConvertFrom-Json } catch { return $text }
}
function Rows($Reply) { return @($Reply.rows) + @($Reply.reply) | Where-Object { $_ } }
function Field([string]$Line, [string]$Key) { if ($Line -cmatch "(?:\A|\s)$Key=(\S+)") { return $Matches[1] } }
function Fail([string]$Why) { Note "**FAIL** $Why"; $script:failures += $Why }
$script:failures = @()

# Integrity and the two heroes' HP, mana, traits and weapons (seatctx integrity).
function Heroes([string]$Tag) {
    $r = Trio @('seatctx', 'integrity')
    $rows = Rows $r
    $primary = @($rows | Where-Object { $_ -cmatch '\Aprimary ' })[0]
    $seat2 = @($rows | Where-Object { $_ -cmatch '\Aseat2 ' })[0]
    $keys = @($rows | Where-Object { $_ -cmatch '\Akeys ' })[0]
    Note "readback $Tag`: primary: $primary | seat2: $seat2 | $keys"
    return [ordered]@{ primary = $primary; seat2 = $seat2; keys = $keys; rows = $rows }
}
function Status([string]$Tag) {
    $r = Trio @('seatctx', 'status')
    Note "status $Tag`: $((Rows $r) -join ' | ')"
    return (Rows $r) -join "`n"
}
# The reward on the floor, take it for a seat, wait for its menu, choose by preference.
function Claim([int]$Seat, [string[]]$Prefer, [string[]]$Avoid) {
    $id = (Trio @('wait', 'reward', '--timeout', '30')).value
    $null = Trio @('reward', 'take', "$Seat", "$id")
    # Pre-state "this god was met in this run" (trio met): no pickup dialogue, the menu opens at once.
    $null = Trio @('wait', 'menu', "$Seat", '--timeout', '5')
    $list = Trio @('reward', 'list', "$Seat")
    $offered = @((Rows $list) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })
    $pick = @($Prefer | Where-Object { $offered -ccontains $_ })[0]
    if (!$pick) { $pick = @($offered | Where-Object { $Avoid -cnotcontains $_ })[0] }
    if (!$pick) { $pick = $offered[0] }
    Note "seat $Seat offered: $($offered -join ',') -> choose $pick"
    $null = Trio @('reward', 'choose', "$Seat", $pick)
    return $pick
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$null = Trio @('record', 'start', $Label)
try {
    # ---- setup (pre-state creation, CLI only) ----------------------------------
    $null = Trio @('seatctx', 'on')
    $null = Trio @('seatctx', 'clear')
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('loot', 'ApolloUpgrade')
    $null = Trio @('enter', 'F_Combat02')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $s = Status 'room1 entered'
    if ($s -cnotmatch 'seat2=load:\d+,setups:1,setup:ok') { Fail 'room 1: seat 2 retail setup not ok' }
    $h0 = Heroes 'room1 integrity'
    if ($h0.keys -cnotmatch 'unexplained=0') { Note "integrity differences room 1: $($h0.rows -join ' | ')" }

    # ---- T1: seat 1 claims Apollo ---------------------------------------------------
    Note "`n## T1 seat 1 claims an Apollo boon`npre: Apollo met this run (no pickup dialogue), env clear (retail Kill), reward on the floor"
    $met = Trio @('met', 'ApolloUpgrade')
    if ($met.met -cnotmatch 'eligible=0 ') { Fail "T1 pre: Apollo pickup dialogue still eligible ($($met.met))" }
    $null = Trio @('env', 'clear')
    $null = Trio @('checkpoint', 'save', 'p2apollo')
    $null = Heroes 'T1 pre'
    $apollo = Claim 1 @('ApolloWeaponBoon', 'ApolloSpecialBoon') @()
    $t1 = Heroes 'T1 post'
    if ($t1.primary -cnotmatch "$apollo") { Fail "T1: primary does not hold $apollo" }
    if ($t1.seat2 -cnotmatch 'traits=none') { Fail 'T1: seat 2 got a trait from seat 1 claim' }

    # ---- T2: seat 2 claims Zeus (next room, CLI room change) ------------------------
    Note "`n## T2 seat 2 claims a Zeus boon`npre: Zeus room entered by CLI, Zeus met this run, env clear, reward on the floor"
    $null = Trio @('loot', 'ZeusUpgrade')
    $null = Trio @('enter', 'F_Combat03')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $met = Trio @('met', 'ZeusUpgrade')
    if ($met.met -cnotmatch 'eligible=0 ') { Fail "T2 pre: Zeus pickup dialogue still eligible ($($met.met))" }
    $null = Trio @('env', 'clear')
    $null = Trio @('checkpoint', 'save', 'p2zeus')
    $t2pre = Heroes 'T2 pre'
    if ($t2pre.primary -cnotmatch "$apollo") { Fail 'T2 pre: primary lost its Apollo boon across the room change' }
    $zeus = Claim 2 @('ZeusWeaponBoon', 'ZeusSpecialBoon') @()
    $t2 = Heroes 'T2 post'
    if ($t2.seat2 -cnotmatch "$zeus") { Fail "T2: seat 2 does not hold $zeus" }
    if ($t2.primary -cmatch "$zeus") { Fail 'T2: primary got the guest grant' }
    # The primary takes a Zeus boon that is neither attack nor special, so the room's exits open.
    $null = Claim 1 @('ZeusManaBoon', 'ZeusSprintBoon', 'ZeusCastBoon') @('ZeusWeaponBoon', 'ZeusSpecialBoon')
    $t2b = Heroes 'T2 primary claimed'

    # ---- T3: seat 2 carries its boon to the next room -------------------------------
    Note "`n## T3 seat 2 carries its boon, HP, mana and weapon to a new room`npre: seat 2 holds $zeus"
    $null = Trio @('enter', 'F_Combat04')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $t3 = Heroes 'T3 post'
    foreach ($key in 'traits', 'hp', 'mana', 'weapons') {
        $a = Field $t2b.seat2 $key; $b = Field $t3.seat2 $key
        if ($a -cne $b) { Fail "T3: seat 2 $key changed across the room change ($a -> $b)" } else { Note "T3 seat 2 $key kept: $b" }
    }
    $s3 = Status 'T3 post'
    if ($s3 -cnotmatch 'seat2=load:\d+,setups:1,setup:ok') { Fail 'T3: seat 2 retail setup not ok in the new room' }
    $null = Trio @('checkpoint', 'save', 'p2held')

    # ---- T4: effects, one controlled action each from the p2held checkpoint ---------
    $kind = if ($zeus -ceq 'ZeusSpecialBoon') { 'special' } else { '' }
    $tests = @(
        @{ name = 'E1 seat 1 attack (Apollo multiplier)'; words = @('strike', '1', '20') },
        @{ name = 'E2 seat 2 attack/special (Zeus on hit)'; words = @('strike', '2', '20') + @($kind | Where-Object { $_ }) },
        @{ name = 'E3 seat 1 same action as E2'; words = @('strike', '1', '20') + @($kind | Where-Object { $_ }) },
        @{ name = 'E4 seat 2 attack (no multiplier boon)'; words = @('strike', '2', '20') },
        @{ name = 'E5 seat 1 hurt (invulnerability frame)'; words = @('hurt', '1', '20') },
        @{ name = 'E6 seat 2 hurt (invulnerability frame)'; words = @('hurt', '2', '20') }
    )
    # Both seats stay god-locked (HP lock, hits land) through every checkpoint restore:
    # the restored room's enemies act during the reset (live run 5: the primary was down before E5).
    $null = Trio @('god', 'all', 'lock')
    $null = Trio @('godkeep', 'on')
    foreach ($t in $tests) {
        Note "`n## $($t.name)`npre: reset p2held (both seats hold their boon, enemies alive), god lock"
        $null = Trio @('reset', 'p2held')
        $null = Trio @('god', 'all', 'lock')
        $pre = Heroes "$($t.name) pre"
        foreach ($h in $pre.primary, $pre.seat2) { if ((Field $h 'hp') -cmatch '\A0/') { Fail "$($t.name): pre-state has a seat at 0 HP ($h)" } }
        if ($pre.seat2 -cnotmatch "$zeus" -or $pre.primary -cnotmatch "$apollo") { Fail "$($t.name): checkpoint lost a boon" }
        $r = Trio $t.words
        Note "post $($t.name): $($r.result)"
        # Retail frames a hit of at least max(MaxHealth x 0.25, 15) (HeroData.lua:42-43, CombatLogic.lua:1917).
        if ($t.words[0] -ceq 'hurt' -and $r.result -cnotmatch 'frame=true') { Fail "$($t.name): no invulnerability frame ($($r.result))" }
        if ($t.words[0] -ceq 'strike') {
            $dealt = [double](Field $r.result 'dealt'); $echo = $r.result -cmatch 'effects=\S*DamageEchoEffect'
            # Seat 1 holds the Apollo multiplier, seat 2 the Zeus echo (DamageEchoEffect applied by its own unit).
            if ($t.words[1] -ceq '1' -and ($dealt -le 20 -or $echo)) { Fail "$($t.name): seat 1 expected dealt > 20 and no echo ($($r.result))" }
            if ($t.words[1] -ceq '2' -and ($dealt -ne 20 -or !$echo)) { Fail "$($t.name): seat 2 expected dealt = 20 and its own echo ($($r.result))" }
        }
    }
    $null = Trio @('godkeep', 'off')
    $end = Status 'end'
    foreach ($inv in 'leak', 'foreignWrite', 'caught', 'error', 'openAtRefresh', 'detectMismatch') {
        if ($end -cmatch "$inv=(\d+)" -and $Matches[1] -ne '0') { Fail "invariant $inv=$($Matches[1])" }
    }
    $iso = Trio @('isolation')
    Note "isolation: $($iso | ConvertTo-Json -Depth 6 -Compress)"
} finally {
    try { $null = Trio @('record', 'stop') } catch { Note "record stop: $_" }
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    Note "saved games compare exit=$LASTEXITCODE"
}
if ($script:failures.Count) { Note "`n$($script:failures.Count) failure(s)"; exit 1 }
Note "`nall checks passed"
