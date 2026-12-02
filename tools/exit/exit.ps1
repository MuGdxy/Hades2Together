# Backend of `h2t.ps1 exit` (D039 cross-room exit vote; docs/exit-vote.md).
# Dot-source this file; Invoke-ExitAction returns an object.
#
#   exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status
#
# Through the local authority control queue (%USERPROFILE%\Hades2Together:
# commands.txt -> Game:ExitVoteCommand -> Game:ExitVote); the reply carries
# the authority's exit status lines. A seat whose game is another process
# votes from its own client: on the resident trio `trio exit <seat> ...`
# (tools/trio). The dual package's guest path went with that topology
# (D060-5, D062-2).
. "$PSScriptRoot/../dual/dual.ps1"

function Get-ExitTargets([string]$LocalControl) {
    return [ordered]@{ control = $LocalControl }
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

function Invoke-ExitAction([string[]]$Words, [string]$LocalControl) {
    $usage = 'Use exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status.'
    if (!$Words -or $Words.Count -lt 1) { throw $usage }
    $op = $Words[0]
    $targets = Get-ExitTargets $LocalControl
    if ($op -ceq 'status' -and $Words.Count -eq 1) {
        $reply = Invoke-ExitControl $targets.control 'exit status'
        return ConvertFrom-ExitLines $reply.lines
    }
    if ($op -cnotin @('start', 'confirm', 'cancel') -or $Words.Count -lt 2 -or $Words[1] -cnotmatch '\A[1-9]\d?\z' -or
        ($op -ceq 'start' -and $Words.Count -notin 2, 3) -or ($op -cne 'start' -and $Words.Count -ne 2) -or
        ($Words.Count -eq 3 -and $Words[2] -cnotmatch '\A[1-9]\d{0,15}\z')) { throw $usage }
    $seat = [int]$Words[1]
    $door = if ($Words.Count -eq 3) { $Words[2] } else { '' }
    $line = "exit $op $seat" + $(if ($door) { " $door" } else { '' })
    $reply = Invoke-ExitControl $targets.control $line
    return [ordered]@{ path = 'control'; seat = $seat; op = $op; door = $door; ok = $reply.ok; reply = $reply.lines[0]
        authority = ConvertFrom-ExitLines $reply.lines }
}
