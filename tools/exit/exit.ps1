# Backend of `h2t.ps1 exit` (D039 cross-room exit vote; docs/exit-vote.md).
# Dot-source this file; Invoke-ExitAction returns an object.
#
#   exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status
#
# The host seat goes through the authority control queue (commands.txt ->
# Game:ExitVoteCommand -> Game:ExitVote). A guest seat goes through its own
# client: the guest probe of a dual package (tools/dual/guest-probe.lua) calls
# Client:exitVote, which sends the exitVote message the authority hands to the
# same Game:ExitVote. The reply carries the authority's exit status lines.
#
# Authority: the current dual package's authority profile when one exists,
# else the local control queue (%USERPROFILE%\Hades2Together).
. "$PSScriptRoot/../dual/dual.ps1"

function Get-ExitTargets([string]$LocalControl) {
    $info = $null
    try { $info = Get-DualCurrent } catch { $info = $null }
    if ($info -and (Test-Path -LiteralPath "$($info.Root)\authority\profile\Hades2Together\status.txt")) {
        return [ordered]@{ control = "$($info.Root)\authority\profile\Hades2Together"
            guest = "$($info.Root)\guest\profile\Hades2Together"; package = $info.Root }
    }
    return [ordered]@{ control = $LocalControl; guest = $null; package = $null }
}

# One control command with a request token; waits for the OK/ERR reply with
# that token in status.txt and its indented lines.
function Invoke-ExitControl([string]$Control, [string]$Line, [int]$TimeoutSeconds = 10) {
    $req = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $stream = [IO.File]::Open("$Control\commands.txt", [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes("$Line req=$req`n")
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $text = Read-DualText "$Control\status.txt"
        if (!$text) { continue }
        $lines = $text -split "\r?\n"
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -cmatch "\A(OK|ERR) .* req=$req\z") {
                $reply = @($lines[$i])
                for ($j = $i + 1; $j -lt $lines.Count -and $lines[$j].StartsWith('  '); $j++) { $reply += $lines[$j].Substring(2) }
                return [pscustomobject]@{ ok = $Matches[1] -ceq 'OK'; lines = $reply }
            }
        }
    }
    throw "No reply to '$Line' within $TimeoutSeconds s (is the authority polling its control queue?)"
}

# Parsed exit status lines (authority/exit_vote.lua ExitVote.lines, Game:ExitVoteLines).
function ConvertFrom-ExitLines([string[]]$Lines) {
    $out = [ordered]@{ requests = @(); prompt = $null; promptTexts = @() }
    foreach ($line in $Lines) {
        $head, $rest = $line -split ' ', 2
        switch -CaseSensitive ($head) {
            'exitVote' { $out.state = Read-DualFields $rest }
            'exitVoting' { $out.voting = Read-DualFields $rest }
            'exitLast' { $out.last = Read-DualFields $rest }
            'exitRequest' { $out.requests += Read-DualFields $rest }
            'exitDoorHook' { $out.doorHook = Read-DualFields $rest }
            'exitPrompt' { $out.prompt = Read-DualFields $rest }
            'exitPromptText' {
                if ($rest -cmatch '\Akey=(\S+) id=(\d+) exists=(\S+) text=(.*)\z') {
                    $out.promptTexts += [ordered]@{ key = $Matches[1]; id = [long]$Matches[2]; exists = $Matches[3] -ceq 'true'; text = $Matches[4] }
                }
            }
        }
    }
    return $out
}

function Get-ExitRequestCount($Parsed, [int]$Seat) {
    foreach ($r in $Parsed.requests) { if ([int]$r.seat -eq $Seat) { return [int]$r.n } }
    return 0
}

function Invoke-ExitGuest($Targets, [int]$Seat, [string]$Op, [string]$Door) {
    if (!$Targets.guest) { throw "Seat $Seat is a guest seat: it votes from its own client, and there is no dual package guest to send from." }
    $view = Read-DualText "$($Targets.guest)\view-status.txt"
    $guestSeat = if ($view -match '(?m)^connection=\S+ seat=(\d+)') { [int]$Matches[1] } else { $null }
    if ($guestSeat -ne $Seat) { throw "The dual guest holds seat $guestSeat, not seat $Seat." }
    $before = Get-ExitRequestCount (ConvertFrom-ExitLines (Invoke-ExitControl $Targets.control 'exit status').lines) $Seat
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $line = "$id $Op" + $(if ($Door) { " $Door" } else { '' })
    $path = "$($Targets.guest)\exit-vote.txt"
    [IO.File]::WriteAllText("$path.tmp", "$line`n")
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force
    $deadline = (Get-Date).AddSeconds(10)
    $reply = $null
    while ((Get-Date) -lt $deadline -and !$reply) {
        Start-Sleep -Milliseconds 100
        $text = Read-DualText "$($Targets.guest)\exit-vote-reply.txt"
        if ($text -and $text.StartsWith("$id ")) { $reply = $text }
    }
    if (!$reply) { throw "The guest did not pick up '$line' within 10 s (guest probe running?)." }
    $sent = $reply -cmatch "\A$id ok "
    $authority = $null
    if ($sent) {
        # The authority's answer: this seat's request counter moves.
        $deadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $deadline) {
            $authority = ConvertFrom-ExitLines (Invoke-ExitControl $Targets.control 'exit status').lines
            if ((Get-ExitRequestCount $authority $Seat) -gt $before) { break }
            Start-Sleep -Milliseconds 100
        }
    }
    $request = $authority.requests | Where-Object { [int]$_.seat -eq $Seat } | Select-Object -First 1
    return [ordered]@{ path = 'guest'; seat = $Seat; op = $Op; door = $Door; guestReply = $reply; sent = $sent
        accepted = $sent -and $request -and [int]$request.n -gt $before -and $request.status -cne 'rejected'
        request = $request; authority = $authority }
}

function Invoke-ExitAction([string[]]$Words, [string]$LocalControl) {
    $usage = 'Use exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status.'
    if (!$Words -or $Words.Count -lt 1) { throw $usage }
    $op = $Words[0]
    $targets = Get-ExitTargets $LocalControl
    if ($op -ceq 'status' -and $Words.Count -eq 1) {
        $reply = Invoke-ExitControl $targets.control 'exit status'
        $status = ConvertFrom-ExitLines $reply.lines
        $status.package = $targets.package
        if ($targets.guest) {
            # The guest window's prompt readback (client/view.lua View.lines).
            $view = Read-DualText "$($targets.guest)\view-status.txt"
            $guest = [ordered]@{}
            foreach ($l in ($view -split "\r?\n")) {
                if ($l -cmatch '\A(exitState|exitSent|exitPrompt) (.*)\z') { $guest[$Matches[1]] = Read-DualFields $Matches[2] }
                if ($l -cmatch '\AexitPromptText key=(\S+) id=(\d+) exists=(\S+) text=(.*)\z') {
                    if (!$guest.texts) { $guest.texts = @() }
                    $guest.texts += [ordered]@{ key = $Matches[1]; id = [long]$Matches[2]; exists = $Matches[3] -ceq 'true'; text = $Matches[4] }
                }
                if ($l -cmatch '\AgateExitVote (.*)\z') { $guest.gateExitVote = Read-DualFields $Matches[1] }
            }
            $status.guest = $guest
        }
        return $status
    }
    if ($op -cnotin @('start', 'confirm', 'cancel') -or $Words.Count -lt 2 -or $Words[1] -cnotmatch '\A[1-9]\d?\z' -or
        ($op -ceq 'start' -and $Words.Count -notin 2, 3) -or ($op -cne 'start' -and $Words.Count -ne 2) -or
        ($Words.Count -eq 3 -and $Words[2] -cnotmatch '\A[1-9]\d{0,15}\z')) { throw $usage }
    $seat = [int]$Words[1]
    $door = if ($Words.Count -eq 3) { $Words[2] } else { '' }
    $line = "exit $op $seat" + $(if ($door) { " $door" } else { '' })
    $reply = Invoke-ExitControl $targets.control $line
    if (!$reply.ok -and $reply.lines[0] -cmatch 'is a guest seat') { return Invoke-ExitGuest $targets $seat $op $door }
    return [ordered]@{ path = 'control'; seat = $seat; op = $op; door = $door; ok = $reply.ok; reply = $reply.lines[0]
        authority = ConvertFrom-ExitLines $reply.lines }
}
