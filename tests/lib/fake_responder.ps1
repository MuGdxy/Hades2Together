# A stand-in for the server probe's state channel in offline trio tests
# (dual-state-control.txt -> dual-state-reply-<id>.txt), driven by explicit
# signals only (D079 for tests, docs/testing.md appendix):
#   - ready: the responder writes responder-ready.txt once its loop runs; the
#     test waits for it (Wait-FakeResponder) before sending anything;
#   - stop: the test writes responder-stop.txt (Stop-FakeResponder); there is
#     no fixed lifetime (the old 90/120 s ones ran out under load);
#   - log: every request and the first line of its reply go to
#     responder-log.txt, printed with the job state when a check fails.
# The handler is a script block run in the job for each request:
#   param($Rest, $Profile, $HandlerArgs) -> reply lines (first line ok|failed ...).
# It keeps any state in files under $Profile (it runs in another process).
# Dot-source this file.

function Start-FakeResponder([string]$Profile, [scriptblock]$Handler, [object[]]$HandlerArgs = @()) {
    foreach ($name in 'responder-ready.txt', 'responder-stop.txt', 'responder-log.txt') {
        Remove-Item -LiteralPath "$Profile\$name" -ErrorAction SilentlyContinue
    }
    $job = Start-Job -ArgumentList $Profile, $Handler.ToString(), $HandlerArgs -ScriptBlock {
        param($profile, $handlerText, $handlerArgs)
        # Cmdlet errors (a Move-Item refused while another process holds the file) must reach
        # the catch blocks below; a job's default (Continue) only prints them and goes on.
        $ErrorActionPreference = 'Stop'
        $handler = [scriptblock]::Create($handlerText)
        $control = "$profile\dual-state-control.txt"
        $stop = "$profile\responder-stop.txt"
        $log = "$profile\responder-log.txt"
        [IO.File]::WriteAllText("$profile\responder-ready.txt.tmp", "pid=$PID`n")
        Move-Item -LiteralPath "$profile\responder-ready.txt.tmp" -Destination "$profile\responder-ready.txt" -Force
        # Protection only: a test that dies without its finally block must not leave the job forever.
        $cap = [DateTime]::UtcNow.AddMinutes(30)
        while (!(Test-Path -LiteralPath $stop) -and [DateTime]::UtcNow -lt $cap) {
            if (Test-Path -LiteralPath $control) {
                # A writer still holding the file open makes the move fail: take it on the next pass.
                try { Move-Item -LiteralPath $control -Destination "$control.taking" -Force } catch { Start-Sleep -Milliseconds 10; continue }
                # A scanner may hold the renamed file for a moment: read again until it opens.
                $taken = $null
                while ($null -eq $taken -and (Test-Path -LiteralPath "$control.taking")) {
                    try { $taken = [IO.File]::ReadAllLines("$control.taking") } catch [IO.IOException] { Start-Sleep -Milliseconds 10 }
                }
                if ($null -eq $taken) { continue }
                foreach ($line in $taken) {
                    if (!$line) { continue }
                    $id, $rest = $line -split ' ', 2
                    try { $out = @(& $handler $rest $profile $handlerArgs) } catch { $out = @("failed responder error: $($_.Exception.Message) tick=1") }
                    [IO.File]::WriteAllText("$profile\dual-state-reply-$id.txt.tmp", ($out -join "`n") + "`n")
                    while (Test-Path -LiteralPath "$profile\dual-state-reply-$id.txt.tmp") {
                        try { Move-Item -LiteralPath "$profile\dual-state-reply-$id.txt.tmp" -Destination "$profile\dual-state-reply-$id.txt" -Force } catch { Start-Sleep -Milliseconds 10 }
                    }
                    try { [IO.File]::AppendAllText($log, "$([DateTime]::UtcNow.ToString('HH:mm:ss.fff')) $id $rest -> $($out[0])`n") } catch { }
                }
                while (Test-Path -LiteralPath "$control.taking") { try { Remove-Item -LiteralPath "$control.taking" -ErrorAction Stop } catch { Start-Sleep -Milliseconds 10 } }
            }
            Start-Sleep -Milliseconds 10
        }
    }
    return $job
}

# What the responder did, for a failing check: job state and errors, ready
# marker, the last requests it answered, anything still unread in the channel.
function Get-FakeResponderReport($Job, [string]$Profile) {
    $lines = @("responder job: $($Job.State)")
    $errors = @(Receive-Job $Job -Keep -ErrorAction SilentlyContinue 2>&1 | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
    foreach ($e in $errors) { $lines += "  error: $e" }
    if ($Job.ChildJobs.Count -and $Job.ChildJobs[0].JobStateInfo.Reason) { $lines += "  reason: $($Job.ChildJobs[0].JobStateInfo.Reason.Message)" }
    $lines += "  ready=$(Test-Path -LiteralPath "$Profile\responder-ready.txt") stop=$(Test-Path -LiteralPath "$Profile\responder-stop.txt")"
    if (Test-Path -LiteralPath "$Profile\responder-log.txt") {
        $log = @([IO.File]::ReadAllLines("$Profile\responder-log.txt"))
        $lines += "  answered $($log.Count) request(s); last:"
        $lines += @($log | Select-Object -Last 8 | ForEach-Object { "    $_" })
    } else { $lines += '  answered no request' }
    foreach ($pending in "$Profile\dual-state-control.txt", "$Profile\dual-state-control.txt.taking") {
        if (Test-Path -LiteralPath $pending) { $lines += "  unread $(Split-Path -Leaf $pending): $(([IO.File]::ReadAllText($pending)).Trim() -replace "`n", ' | ')" }
    }
    return ($lines -join "`n")
}

# Waits for the ready marker (the job's process start is slow under load: the
# timeout only guards a job that never starts).
function Wait-FakeResponder($Job, [string]$Profile, [double]$TimeoutSeconds = 60) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while (!(Test-Path -LiteralPath "$Profile\responder-ready.txt")) {
        if ($Job.State -in 'Failed', 'Completed', 'Stopped' -or [DateTime]::UtcNow -ge $deadline) {
            throw "fake responder not ready after $TimeoutSeconds s`n$(Get-FakeResponderReport $Job $Profile)"
        }
        Start-Sleep -Milliseconds 20
    }
}

# Asks the loop to end, waits for it (bounded), and removes the job.
function Stop-FakeResponder($Job, [string]$Profile) {
    if (!$Job) { return }
    if (Test-Path -LiteralPath $Profile) { [IO.File]::WriteAllText("$Profile\responder-stop.txt", "stop`n") }
    $null = Wait-Job $Job -Timeout 30
    Stop-Job $Job -ErrorAction SilentlyContinue
    Remove-Job $Job -Force -ErrorAction SilentlyContinue
}
