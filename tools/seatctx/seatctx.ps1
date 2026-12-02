# Backend of `h2t.ps1 seatctx` (D047 seat context, docs/seat-context.md).
# Dot-source this file; Invoke-SeatContextAction returns an object.
#
#   seatctx on | off | status | clear | integrity [seat] | fields [seat] [key ...] | representative lowest-live|<seat>
#
# Goes through the authority control queue (commands.txt -> Game:SeatContextCommand)
# of the current dual package's authority when one exists, else the local
# control queue (%USERPROFILE%\Hades2Together), as h2t.ps1 exit does.
. "$PSScriptRoot/../exit/exit.ps1"

# The status rows of hack/seat_context.lua (Ctx.lines) as fields.
function ConvertFrom-SeatContextLines([string[]]$Lines) {
    $out = [ordered]@{}
    foreach ($line in $Lines) {
        $head, $rest = $line -split ' ', 2
        switch -CaseSensitive ($head) {
            'seatContext' { $out.state = Read-DualFields $rest }
            'seatContextCounters' { $out.counters = Read-DualFields $rest }
            'seatContextSeats' { $out.seats = Read-DualFields $rest }
            'seatContextSetup' { $out.setup = Read-DualFields $rest }
            'seatContextIntegrity' { $out.integrity = Read-DualFields $rest }
            'seatContextHandlers' { $out.handlers = $rest }
        }
    }
    return $out
}

function Invoke-SeatContextAction([string[]]$Words, [string]$LocalControl) {
    $usage = 'Use seatctx on | off | status | clear | integrity [seat] | fields [seat] [key ...] | representative lowest-live|<seat>.'
    if (!$Words -or $Words.Count -lt 1) { throw $usage }
    $op = $Words[0]
    if ($op -cin 'on', 'off', 'status', 'clear') {
        if ($Words.Count -ne 1) { throw $usage }
        $line = "seatctx $op"
    } elseif ($op -ceq 'integrity' -and $Words.Count -le 2 -and ($Words.Count -eq 1 -or $Words[1] -cmatch '\A[1-9][0-9]?\z')) {
        $line = ($Words -join ' ')
        $line = "seatctx $line"
    } elseif ($op -ceq 'fields' -and @($Words | Select-Object -Skip 1 | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9_.]{1,64}\z' }).Count -eq 0) {
        # Per-seat world fields (D047 P4): [seat] then field names.
        $line = "seatctx $($Words -join ' ')"
    } elseif ($op -ceq 'representative' -and $Words.Count -eq 2 -and $Words[1] -cmatch '\A(lowest-live|[1-9][0-9]?)\z') {
        $line = "seatctx representative $($Words[1])"
    } else { throw $usage }
    $targets = Get-ExitTargets $LocalControl
    $reply = Invoke-ExitControl $targets.control $line
    if ($op -cin 'integrity', 'fields') {
        return [ordered]@{ ok = $reply.ok; command = $line; reply = $reply.lines[0]; control = $targets.control
            rows = @($reply.lines | Select-Object -Skip 1 | ForEach-Object { $_.Trim() }) }
    }
    $parsed = ConvertFrom-SeatContextLines @($reply.lines | Select-Object -Skip 1)
    return [ordered]@{ ok = $reply.ok; command = $line; reply = $reply.lines[0]; control = $targets.control
        state = $parsed.state; counters = $parsed.counters; seats = $parsed.seats; setup = $parsed.setup
        integrity = $parsed.integrity; handlers = $parsed.handlers }
}
