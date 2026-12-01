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
            'puppets' { $status.puppetSummary = $fields }
            'puppet' { $status.puppets += $fields }
            'puppetFailures' { $status.puppetFailures = $rest }
            'localHero' { $status.localHero = $fields }
            'door' { $status.doors += $fields }
            default {
                if ($line -match '\A(localRoom|connection|viewError)=') { foreach ($k in (Read-DualFields $line).Keys) { $status[$k] = (Read-DualFields $line)[$k] } }
            }
        }
    }
    return $status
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
            if ($Words.Count -notin 2, 3) { throw 'Use view check <trace> [view-status.txt].' }
            $info = Get-DualCurrent
            $status = if ($Words.Count -eq 3) { $Words[2] } else { "$(Get-ViewGuestProfile $info)\view-status.txt" }
            $out = & $python @('check', $Words[1], $status)
            return ($out -join "`n" | ConvertFrom-Json)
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
            return [ordered]@{ usage = 'view synth <out> [options] | replay <trace> | stop | status | capture <label> | check <trace> [status] | anim <k> <clip> [Key=Value ...]' }
        }
    }
}
