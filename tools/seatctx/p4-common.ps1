# Shared helpers of the P4 live scripts (p4-live.ps1, p4b-live.ps1): status and guest
# view readbacks on the resident trio, per-seat field reads, HP, hurt parts.
# Dot-source after setting $Out and $Label.
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\p2-common.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
function ReadShared([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1 s"
}
# The game rewrites status.txt several times a second: a read can catch it
# half written (run 4 read no hooks line); retry for 2 s.
function Line([string]$Head) {
    for ($i = 0; $i -lt 20; $i++) {
        $row = @((ReadShared "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row }
        Start-Sleep -Milliseconds 100
    }
    return $null
}
# Guest presentation (docs/testing.md rule 9): puppets, viewGuard errors, own HUD HP.
function GuestView([int]$Seat) {
    $text = ReadShared "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    $p = @($text -split "`n" | Where-Object { $_ -cmatch '\Apuppets ' })[0]
    $v = @($text -split "`n" | Where-Object { $_ -cmatch '\AviewGuard ' })[0]
    $o = @($text -split "`n" | Where-Object { $_ -cmatch '\AownSeat ' })[0]
    return [ordered]@{ puppets = [int](Field $p 'count'); errors = [int](Field $v 'errors')
        localHp = Field $o 'hudLocalHp'; authHp = Field $o 'hudAuthHp' }
}
function Num([string]$Text) { if ($Text -cmatch '\A-?[0-9.]+\z') { return [double]$Text } return $null }
# Each guest draws puppets, no new viewGuard error, and its own HUD shows the
# server's HP for its seat (polled: the next snapshots carry it).
function CheckGuests([string]$Tag, $Hp) {
    foreach ($seat in 1, 2) {
        $deadline = (Get-Date).AddSeconds(6)
        do { $v = GuestView $seat; $okHp = !$Hp -or ((Num $v.localHp) -eq $Hp[$seat] -and (Num $v.authHp) -eq $Hp[$seat])
            if (!$okHp) { Start-Sleep -Milliseconds 200 } } while (!$okHp -and (Get-Date) -lt $deadline)
        $delta = $v.errors - $script:guestErrors0[$seat]
        Note "guest $seat view $Tag`: puppets=$($v.puppets) viewGuardErrors+$delta hudLocalHp=$($v.localHp) hudAuthHp=$($v.authHp)"
        if ($v.puppets -le 0) { Fail "$Tag`: guest $seat draws no puppet" }
        if ($delta -ne 0) { Fail "$Tag`: guest $seat viewGuard errors +$delta" }
        if (!$okHp) { Fail "$Tag`: guest $seat HUD HP $($v.localHp)/$($v.authHp), server $($Hp[$seat])" }
    }
}
# seatctx fields <key>: { seat -> value }.
function SeatField([string]$Key) {
    $r = Trio @('seatctx', 'fields', $Key)
    $out = @{}
    foreach ($row in (Rows $r)) { if ($row -cmatch "\Aseat(\d+) $Key=(\S+)") { $out[[int]$Matches[1]] = $Matches[2] } }
    return $out
}
function WaitField([string]$Key, [scriptblock]$Done, [int]$Seconds, [string]$What) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do { $v = SeatField $Key; if (& $Done $v) { return $v }; Start-Sleep -Milliseconds 250 } while ((Get-Date) -lt $deadline)
    Fail "$What`: $Key stayed $(($v.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name):$($_.Value)" }) -join ',') for $Seconds s"
    return $v
}
function Hp([int]$Seat) {
    $h = Heroes "hp$Seat"
    $row = if ($Seat -eq 1) { $h.primary } else { $h.seat2 }
    return Num ((Field $row 'hp') -replace '/.*', '')
}
# One hurt part per hit: { seat; before; after; frame }.
function HurtParts([string]$Result) {
    $parts = @()
    foreach ($m in [regex]::Matches($Result, 'seat=(\d+) unit=\S+ attacker=\S+ before=(\S+) after=(\S+) frame=(\S+)')) {
        $parts += [ordered]@{ seat = [int]$m.Groups[1].Value; before = $m.Groups[2].Value; after = $m.Groups[3].Value; frame = $m.Groups[4].Value }
    }
    return $parts
}

