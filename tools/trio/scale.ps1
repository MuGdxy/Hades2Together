# Test readback of the enemy scale by the online count (D058-7, docs/scale.md):
#   trio scale status [--timeout s]
# The server's `scale status` (src/hack/enemy_scale.lua: the factors in force and one
# row per live enemy with hp, maxHp, pct, armor, base = the MaxHealth data before the factor, k, eligible)
# plus each guest's view of the same enemies (view-units.txt, tools/trace/view-probe.lua:
# the unit entities of its newest snapshot with hp/mhp and its puppet). Polled until
# every guest shows every server enemy with the server's maxHp and hp (within 1) and a
# puppet (the enemies the rule applies to, eligible=true), or the timeout (D053: the last readback either way, match=false).
# Dot-sourced by trio.ps1.

function Read-TrioGuestUnits($Info, [string]$Guest) {
    $text = Read-DualText "$(Get-TrioProfile $Info $Guest)\view-units.txt"
    $out = [ordered]@{ header = $null; units = @() }
    foreach ($line in ($text -split "\r?\n")) {
        if ($line -cmatch '\AviewUnits (.*)\z') { $out.header = Read-DualFields $Matches[1] }
        elseif ($line -cmatch '\Aunit (.*)\z') { $out.units += Read-DualFields $Matches[1] }
    }
    return $out
}

function Test-TrioScaleClose([string]$A, [string]$B) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $x = 0.0; $y = 0.0
    if (![double]::TryParse($A, [Globalization.NumberStyles]::Float, $inv, [ref]$x)) { return $false }
    if (![double]::TryParse($B, [Globalization.NumberStyles]::Float, $inv, [ref]$y)) { return $false }
    return [Math]::Abs($x - $y) -le 1
}

function Get-TrioScaleReadback($Info, [double]$TimeoutSeconds = 5) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $reply = Invoke-TrioControl $Info 'scale status' 5000
        if (!$reply.ok) { throw "trio scale: $($reply.header) $($reply.rows -join '; ')" }
        $line = @($reply.rows | Where-Object { $_ -cmatch '\Ascale ' }) | Select-Object -First 1
        $server = [ordered]@{ line = $line; fields = (Read-DualFields ($line -replace '\Ascale ', '')); units = @() }
        foreach ($row in $reply.rows) { if ($row -cmatch '\Aunit (.*)\z') { $server.units += Read-DualFields $Matches[1] } }
        $guests = [ordered]@{}
        $match = $true
        foreach ($guest in $script:TrioGuests) {
            $view = Read-TrioGuestUnits $Info $guest
            $rows = @()
            $ok = $true
            foreach ($u in @($server.units | Where-Object { $_.eligible -ceq 'true' })) {
                $g = @($view.units | Where-Object { $_.id -ceq $u.id }) | Select-Object -First 1
                $same = $g -and (Test-TrioScaleClose $g.mhp $u.maxHp) -and (Test-TrioScaleClose $g.hp $u.hp) -and $g.puppet -cne 'none'
                if (!$same) { $ok = $false }
                $rows += [ordered]@{ id = $u.id; name = $u.name; hp = $g.hp; mhp = $g.mhp; puppet = $g.puppet; same = [bool]$same }
            }
            $guests[$guest] = [ordered]@{ match = $ok; tick = $view.header.tick; room = $view.header.room; puppets = $view.header.puppets
                errors = $view.header.errors; units = $rows }
            $match = $match -and $ok
        }
        if ($match) { break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return [ordered]@{ match = $match; server = $server; guests = $guests }
}

function Invoke-TrioScaleAction([string[]]$Words) {
    $timeout = 5.0
    $ok = $Words.Count -ge 2 -and $Words[1] -ceq 'status'
    if ($Words.Count -eq 4 -and $Words[2] -ceq '--timeout' -and $Words[3] -cmatch '\A\d{1,3}(\.\d+)?\z') { $timeout = [double]$Words[3] }
    elseif ($Words.Count -ne 2) { $ok = $false }
    if (!$ok) { throw 'Use trio scale status [--timeout s].' }
    return Get-TrioScaleReadback (Get-TrioInfo) $timeout
}
