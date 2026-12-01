# Test-only backend for `h2t.ps1 view` (docs/guest-view.md): replay a §9 trace
# into the guest of the current dual package, read its guest view status,
# capture its window. Dot-source this file; Invoke-ViewAction returns objects.
. "$PSScriptRoot/../dual/dual.ps1"

function Get-ViewPython { return (Get-Command python.exe -ErrorAction Stop).Source }

function Get-ViewGuestProfile($Info) { return "$($Info.Root)\guest\profile\Hades2Together" }

function Stop-ViewReplay($Info) {
    $pidFile = "$($Info.Root)\view-replay.pid"
    $text = Read-DualText $pidFile
    if (!$text) { return $null }
    $id, $ticks = $text -split ' '
    $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
    if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks) {
        $process.Kill(); $null = $process.WaitForExit(5000)
        Remove-Item -LiteralPath $pidFile
        return [int]$id
    }
    Remove-Item -LiteralPath $pidFile
    return $null
}

# Parses view-status.txt (src/client/view.lua View.publish) into an object.
function Read-ViewStatus([string]$Path) {
    $text = Read-DualText $Path
    if (!$text) { return $null }
    $lines = $text -split "`r?`n"
    $status = [ordered]@{ complete = $lines -contains 'viewStatus=complete'; puppets = @(); doors = @(); gateLog = @() }
    foreach ($line in $lines) {
        $head, $rest = $line -split ' ', 2
        $fields = Read-DualFields $rest
        switch -CaseSensitive ($head) {
            'view' { $status.view = $fields }
            'gate' { $status.gate = $fields }
            'gateHero' { $status.gateHero = $fields }
            'gateRejected' { $status.gateRejected = $fields }
            'gateStock' { $status.gateStock = $fields }
            'gateStepFailures' { $status.gateStepFailures = $rest }
            'gateLog' { $status.gateLog += $rest }
            'registry' { if (!$status.registries) { $status.registries = [ordered]@{} }; $n, $r = $rest -split ' ', 2; $status.registries[$n] = Read-DualFields $r }
            'viewEvents' { $status.viewEvents = $fields }
            'seatAlign' { $status.seatAlign = $fields }
            'seatDeviation' { $status.seatDeviation = $fields }
            'seatHud' { $status.seatHud = $fields }
            'ownSeat' { $status.ownSeat = $fields }
            'ownInput' { $status.ownInput = $fields }
            'ownStarts' { $status.ownStarts = $rest }
            'puppets' { $status.puppetSummary = $fields }
            'puppet' { $status.puppets += $fields }
            'puppetFailures' { $status.puppetFailures = $rest }
            'localHero' { $status.localHero = $fields }
            'door' { $status.doors += $fields }
            # D039 exit vote: room.exit of the newest snapshot, the last request sent, the prompt.
            'exitState' { $status.exitState = $fields }
            'exitSent' { $status.exitSent = $fields }
            'exitPrompt' { $status.exitPrompt = $fields }
            'exitPromptText' {
                if ($rest -cmatch '\Akey=(\S+) id=(\d+) exists=(\S+) text=(.*)\z') {
                    if (!$status.exitPromptTexts) { $status.exitPromptTexts = @() }
                    $status.exitPromptTexts += [ordered]@{ key = $Matches[1]; id = [long]$Matches[2]; exists = $Matches[3] -ceq 'true'; text = $Matches[4] }
                }
            }
            'gateExitVote' { $status.gateExitVote = $fields }
            default {
                if ($line -match '\A(localRoom|connection|viewError)=') { foreach ($k in (Read-DualFields $line).Keys) { $status[$k] = (Read-DualFields $line)[$k] } }
            }
        }
    }
    return $status
}

# One own seat segment `x y buttons seconds`; buttons is a mask (0-3, 16) or
# Attack1/Attack2/Use names joined with '+'.
# Optional $Aim: degrees in the stock angle frame (0 = right, 90 = up the
# screen), the 5th field of the own seat segment (src/hack/aim.lua).
function ConvertTo-OwnSegment([string]$TextX, [string]$TextY, [string]$Buttons, [string]$Seconds, [string]$Aim = '') {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $x = 0.0; $y = 0.0; $s = 0.0
    if (![double]::TryParse($TextX, [Globalization.NumberStyles]::Float, $inv, [ref]$x) -or ![double]::TryParse($TextY, [Globalization.NumberStyles]::Float, $inv, [ref]$y) -or
        [Math]::Abs($x) -gt 1 -or [Math]::Abs($y) -gt 1) { throw 'x and y must be numbers in [-1, 1].' }
    if (![double]::TryParse($Seconds, [Globalization.NumberStyles]::Float, $inv, [ref]$s) -or $s -lt 0 -or $s -gt 600) { throw 'seconds must be in [0, 600].' }
    $mask = 0
    if ($Buttons -match '\A\d+\z') { $mask = [int]$Buttons }
    else { foreach ($name in $Buttons -split '\+') { $bit = @{ Attack1 = 1; Attack2 = 2; Use = 16 }[$name]; if ($null -eq $bit) { throw "Unknown button $name (Attack1, Attack2, Use)." }; $mask = $mask -bor $bit } }
    if ($mask -notin 0, 1, 2, 3, 16) { throw 'buttons: 0-3 (Attack1/Attack2) or 16 (Use).' }
    $segment = '{0} {1} {2} {3}' -f $x.ToString($inv), $y.ToString($inv), $mask, $s.ToString($inv)
    if ($Aim) {
        $a = 0.0
        if (![double]::TryParse($Aim, [Globalization.NumberStyles]::Float, $inv, [ref]$a) -or [double]::IsNaN($a) -or [double]::IsInfinity($a)) { throw 'aim must be an angle in degrees.' }
        $a = (($a % 360) + 360) % 360
        $segment += ' ' + $a.ToString($inv)
    }
    return $segment
}

function Invoke-ViewAction([string[]]$Words) {
    $op = if ($Words.Count) { $Words[0] } else { 'help' }
    $python = { param([string[]]$ArgList) & (Get-ViewPython) "$PSScriptRoot/trace.py" @ArgList }
    switch -CaseSensitive ($op) {
        'synth' {
            if ($Words.Count -lt 2) { throw 'Use view synth <out> [--scenario main|static|clips] [--origin X,Y] [--door-id N] ...' }
            $out = & $python @($Words | Select-Object -Skip 1)
            if ($LASTEXITCODE) { throw "synth failed: $out" }
            return ($out | ConvertFrom-Json)
        }
        'replay' {
            if ($Words.Count -ne 2) { throw 'Use view replay <trace>.' }
            $trace = (Resolve-Path -LiteralPath $Words[1]).Path
            $info = Get-DualCurrent
            $stopped = Stop-ViewReplay $info
            $state = "$($info.Root)\view-replay.json"
            if (Test-Path -LiteralPath $state) { Remove-Item -LiteralPath $state }
            $port = ($info.Endpoint -split ':')[-1]
            $arguments = @("`"$PSScriptRoot\trace.py`"", 'replay', "`"$trace`"", '--port', $port, '--state', "`"$state`"")
            $process = Start-Process -FilePath (Get-ViewPython) -ArgumentList $arguments -WindowStyle Hidden -PassThru
            [IO.File]::WriteAllText("$($info.Root)\view-replay.pid", "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)")
            [IO.File]::AppendAllText("$($info.Root)\dual-events.txt", ("{0} view replay pid={1} trace={2}`r`n" -f [DateTime]::UtcNow.ToString('o'), $process.Id, $trace))
            return [ordered]@{ replay = $process.Id; trace = $trace; port = [int]$port; state = $state; stoppedPrevious = $stopped
                note = 'The guest connects within a second; view status shows progress.' }
        }
        'stop' {
            $info = Get-DualCurrent
            return [ordered]@{ stoppedReplay = Stop-ViewReplay $info }
        }
        'status' {
            $info = Get-DualCurrent
            $replay = Read-DualText "$($info.Root)\view-replay.json"
            return [ordered]@{
                root = $info.Root; map = $info.Map; guestView = $info.GuestView
                guest = Get-DualInstanceStatus $info 'guest'
                replay = if ($replay) { $replay | ConvertFrom-Json } else { $null }
                view = Read-ViewStatus "$(Get-ViewGuestProfile $info)\view-status.txt"
            }
        }
        'capture' {
            if ($Words.Count -ne 2 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_-]+\z') { throw 'Use view capture <label>.' }
            $info = Get-DualCurrent
            $dir = "$($info.Root)\captures"
            $null = New-Item -ItemType Directory $dir -Force
            $shot = @(& "$PSScriptRoot/../dual/capture.ps1" -Label $Words[1] -OutDir $dir | Where-Object { $_ -like 'guest *' })
            $statusCopy = "$dir\$($Words[1])-view-status.txt"
            $text = Read-DualText "$(Get-ViewGuestProfile $info)\view-status.txt"
            if ($text) { [IO.File]::WriteAllText($statusCopy, $text) }
            return [ordered]@{ capture = $shot; status = $statusCopy; view = Read-ViewStatus $statusCopy }
        }
        'check' {
            if ($Words.Count -notin 1, 2, 3) { throw 'Use view check [<trace>|own] [view-status.txt].' }
            $info = Get-DualCurrent
            if ($Words.Count -eq 1 -or $Words[1] -ceq 'own') {
                # Own seat only (no trace): steady-state position and HUD (client/own_seat.lua).
                $status = if ($Words.Count -eq 3) { $Words[2] } else { "$(Get-ViewGuestProfile $info)\view-status.txt" }
                $out = & $python @('own', $status)
                return ($out -join "`n" | ConvertFrom-Json)
            }
            $status = if ($Words.Count -eq 3) { $Words[2] } else { "$(Get-ViewGuestProfile $info)\view-status.txt" }
            $out = & $python @('check', $Words[1], $status)
            return ($out -join "`n" | ConvertFrom-Json)
        }
        'input' {
            # The own seat (client/own_seat.lua): one segment through the local stock pad and to the authority.
            $info = Get-DualCurrent
            if (!$info.GuestView) { throw 'view input needs a guest view package (dual prepare ... guestview).' }
            if ($Words.Count -eq 2 -and $Words[1] -ceq 'stop') { return [ordered]@{ ownScript = (Write-DualOwnInput $info @()); stopped = $true } }
            # Trailing `aim <degrees>`: a mouse-mode sample (D044, src/hack/aim.lua).
            $aim = ''
            if ($Words.Count -ge 5 -and $Words[$Words.Count - 2] -ceq 'aim') {
                $aim = $Words[$Words.Count - 1]
                $Words = @($Words | Select-Object -First ($Words.Count - 2))
            }
            if ($Words.Count -notin 3, 4, 5) { throw 'Use view input <x> <y> [buttons] [seconds] [aim <degrees>] | view input stop.' }
            $segment = ConvertTo-OwnSegment $Words[1] $Words[2] $(if ($Words.Count -ge 4) { $Words[3] } else { '0' }) $(if ($Words.Count -eq 5) { $Words[4] } else { '0.6' }) $aim
            return [ordered]@{ queued = $segment; ownScript = (Write-DualOwnInput $info @($segment)) }
        }
        'script' {
            # A file of `x y buttons seconds [aimDegrees]` lines (# comments allowed), played in order.
            if ($Words.Count -ne 2) { throw 'Use view script <file>.' }
            $info = Get-DualCurrent
            if (!$info.GuestView) { throw 'view script needs a guest view package (dual prepare ... guestview).' }
            $segments = @()
            foreach ($line in [IO.File]::ReadAllLines((Resolve-Path -LiteralPath $Words[1]).Path)) {
                $text = ($line -replace '#.*$', '').Trim()
                if (!$text) { continue }
                $w = @($text -split '\s+')
                if ($w.Count -notin 4, 5) { throw "Bad script line: $line" }
                $segments += ConvertTo-OwnSegment $w[0] $w[1] $w[2] $w[3] $(if ($w.Count -eq 5) { $w[4] } else { '' })
            }
            if (!$segments.Count) { throw 'The script has no segments.' }
            $total = ($segments | ForEach-Object { [double](($_ -split ' ')[3]) } | Measure-Object -Sum).Sum
            return [ordered]@{ ownScript = (Write-DualOwnInput $info $segments); segments = $segments.Count; seconds = $total }
        }
        'anim' {
            if ($Words.Count -lt 3 -or $Words[1] -cnotmatch '\A[A-Za-z0-9_:]+\z' -or $Words[2] -cnotmatch '\A[A-Za-z0-9_]+\z' -or
                @($Words | Select-Object -Skip 3 | Where-Object { $_ -cnotmatch '\A[A-Za-z]+=[A-Za-z0-9_.-]+\z' }).Count) {
                throw 'Use view anim <k> <clip> [Key=Value ...].'
            }
            $info = Get-DualCurrent
            $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $path = "$(Get-ViewGuestProfile $info)\view-probe.txt"
            [IO.File]::WriteAllText("$path.tmp", "$id $($Words -join ' ')`n")
            Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
            return [ordered]@{ queued = $id; line = ($Words -join ' ') }
        }
        default {
            return [ordered]@{ usage = 'view synth <out> [options] | replay <trace> | stop | status | capture <label> | check [<trace>|own] [status] | input <x> <y> [buttons] [seconds] | input stop | script <file> | anim <k> <clip> [Key=Value ...]' }
        }
    }
}
