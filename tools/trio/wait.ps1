# Test-only: `trio wait <condition> [--timeout s]` (D053, docs/trio.md). Polls
# the readbacks every 100 ms and returns as soon as the condition holds, with
# the time it took; on timeout it fails and prints the readback of that moment.
# Live scripts advance the game flow with this, never with a fixed sleep.
# Dot-sourced by trio.ps1.
#
# Conditions (server readbacks unless noted):
#   room=<map>            dual-fingerprint room
#   barrier=<phase>       status.txt roomSync phase (running | waiting | released ...)
#   cleared               the room's encounter completed (fingerprint encounterDone)
#   reward                a reward pickup in the room (reward list 1); value = its id
#   menu <seat>           that seat's boon menu is open (reward list <seat>: menu/option rows)
#   door=unlocked         exits unlocked (fingerprint exitsUnlocked)
#   seat-ready <seat>     the barrier has that seat's roomReady (roomSync ready=<seat>@...)
#   exit=<go|void|timeout> a new exit vote decision with that result (exitLast)
#   idle <seat>           guest: own-seat script ended and the seat is steady

function Read-TrioServerStatus($Info) {
    $text = Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt"
    $lines = [ordered]@{}
    foreach ($line in ($text -split "\r?\n")) {
        if ($line -cmatch '\A(roomSync|exitVote|exitLast) ') { $lines[$Matches[1]] = Read-DualFields $line }
    }
    return $lines
}

# One `reward list <seat>` round trip through the server's control queue.
function Invoke-TrioRewardList($Info, [int]$Seat, [int]$TimeoutMs = 1500) { return Invoke-TrioControl $Info "reward list $Seat" $TimeoutMs }

# One control line (h2t.ps1 command syntax) with a request token through the
# server's commands.txt; the reply is the OK/ERR line with the token and its rows.
function Invoke-TrioControl($Info, [string]$Line, [int]$TimeoutMs = 1500) {
    $profile = Get-TrioProfile $Info 'server'
    $req = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $stream = [IO.File]::Open("$profile\commands.txt", [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try { $bytes = [Text.Encoding]::UTF8.GetBytes("$Line req=$req`n"); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 50
        $lines = @((Read-DualText "$profile\status.txt") -split "\r?\n")
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -cmatch "\A(OK|ERR) .* req=$req\z") {
                $rows = @()
                for ($j = $i + 1; $j -lt $lines.Count -and $lines[$j].StartsWith('  '); $j++) { $rows += $lines[$j].Trim() }
                return [ordered]@{ ok = $Matches[1] -ceq 'OK'; header = $lines[$i]; rows = $rows }
            }
        }
    }
    return [ordered]@{ ok = $false; header = 'no reply'; rows = @() }
}

function Test-TrioCondition($Info, [string]$Kind, [string]$Arg, $Start) {
    $fp = Read-DualFields ((Read-DualText "$(Get-TrioProfile $Info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
    $st = Read-TrioServerStatus $Info
    switch -CaseSensitive ($Kind) {
        'room' { return @(($fp.room -ceq $Arg), $fp.room) }
        'barrier' { return @(($st.roomSync.phase -ceq $Arg), $st.roomSync.phase) }
        'cleared' { return @(($fp.encounterDone -ceq 'true'), "encounter=$($fp.encounter) done=$($fp.encounterDone) enemies=$($fp.enemies)") }
        'door' { return @(($fp.exitsUnlocked -ceq 'true'), "exitsUnlocked=$($fp.exitsUnlocked)") }
        'dialogue' {
            # Retail PlayingTextLines on the server (probe dual-dialogue.txt): idle = no dialogue playing.
            $line = Read-DualText "$(Get-TrioProfile $Info 'server')\dual-dialogue.txt"
            $fields = Read-DualFields ($line -replace '\Adialogue ', '')
            $playing = $fields.playing -ceq 'true'
            return @(($(if ($Arg -ceq 'playing') { $playing } else { $line -and !$playing })), $line)
        }
        'seat-ready' {
            $ready = [string]$st.roomSync.ready
            return @(($ready -cmatch "(\A|,)$Arg@"), "ready=$ready phase=$($st.roomSync.phase)")
        }
        'exit' {
            $last = $st.exitLast
            # New: started at or after --after (unix seconds, e.g. the at= of trio exit start), else a
            # higher id than at the wait start (ids restart at 1 after a reset).
            $new = if ($null -ne $Start.after) { $last -and $last.t0 -and [double]$last.t0 -ge $Start.after - 0.5 }
                else { $last -and $last.id -and ($null -eq $Start.exitId -or [long]$last.id -gt [long]$Start.exitId) }
            return @(([bool]$new -and $last.result -ceq $Arg), "exitLast id=$($last.id) result=$($last.result) elapsed=$($last.elapsed) reason=$($last.reason) phase=$($st.exitVote.phase)")
        }
        'reward' {
            $list = Invoke-TrioRewardList $Info 1
            $row = @($list.rows | Where-Object { $_ -cmatch '\Areward id=(\d+)' }) | Select-Object -First 1
            if ($row -and $row -cmatch '\Areward id=(\d+)') { return @($true, $Matches[1]) }
            return @($false, ($list.rows -join '; '))
        }
        'idle' {
            # Guest readback: its own-seat script ended and the seat is steady (no input for 1 s).
            $view = Get-DualViewStatus $Info "guest$Arg"
            $idle = $view -and $view.ownInput.active -ceq 'false' -and $view.ownSeat.steady -ceq 'true'
            return @([bool]$idle, "active=$($view.ownInput.active) steady=$($view.ownSeat.steady)")
        }
        'menu' {
            $list = Invoke-TrioRewardList $Info ([int]$Arg)
            # The primary's stock menu takes a choice once it reports input=ready (stock_reward.lua).
            $open = @($list.rows | Where-Object { $_ -cmatch '\A(menu source=|option name=)' }).Count -gt 0 -and
                @($list.rows | Where-Object { $_ -cmatch '\Amenu source=.* input=waiting' }).Count -eq 0
            return @($open, ($list.rows -join '; '))
        }
    }
    throw "Unknown condition $Kind."
}

function Invoke-TrioWait([string[]]$Words) {
    $timeout = 60.0
    $after = $null
    $rest = @()
    for ($i = 1; $i -lt $Words.Count; $i++) {
        if ($Words[$i] -ceq '--timeout' -and $i + 1 -lt $Words.Count) { $timeout = [double]$Words[++$i] }
        elseif ($Words[$i] -ceq '--after' -and $i + 1 -lt $Words.Count) { $after = [double]::Parse($Words[++$i], [Globalization.CultureInfo]::InvariantCulture) }
        else { $rest += $Words[$i] }
    }
    $usage = 'Use trio wait room=<map> | barrier=<phase> | cleared | reward | menu <seat> | door=unlocked | dialogue=idle|playing | seat-ready <seat> | idle <seat> | exit=<go|void|timeout> [--after unixSeconds] [--timeout s].'
    if (!$rest.Count -or $timeout -le 0 -or $timeout -gt 3600) { throw $usage }
    $kind = $null; $arg = $null
    if ($rest[0] -cmatch '\A(room|barrier|door|exit|dialogue)=([A-Za-z0-9_]+)\z' -and $rest.Count -eq 1) { $kind = $Matches[1]; $arg = $Matches[2] }
    elseif ($rest[0] -cin 'cleared', 'reward' -and $rest.Count -eq 1) { $kind = $rest[0] }
    elseif ($rest[0] -cin 'menu', 'seat-ready', 'idle' -and $rest.Count -eq 2 -and $rest[1] -cmatch '\A[1-4]\z') { $kind = $rest[0]; $arg = $rest[1] }
    if (!$kind -or ($kind -ceq 'door' -and $arg -cne 'unlocked') -or ($kind -ceq 'exit' -and $arg -cnotin 'go', 'void', 'timeout') -or
        ($kind -ceq 'dialogue' -and $arg -cnotin 'idle', 'playing')) { throw $usage }
    $info = Get-TrioInfo
    $st = Read-TrioServerStatus $info
    $start = @{ exitId = if ($st.exitLast) { $st.exitLast.id } else { $null }; after = $after }
    $begin = [DateTime]::UtcNow
    $deadline = $begin.AddSeconds($timeout)
    $polls = 0
    do {
        $polls++
        $met, $value = Test-TrioCondition $info $kind $arg $start
        if ($met) {
            return [ordered]@{ condition = ($rest -join ' '); met = $true; ms = [int]([DateTime]::UtcNow - $begin).TotalMilliseconds; value = $value; polls = $polls }
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    $fp = Read-DualFields ((Read-DualText "$(Get-TrioProfile $info 'server')\dual-fingerprint.txt") -replace '\Afp ', '')
    throw ("trio wait $($rest -join ' ') timed out after $timeout s; last=$value; room=$($fp.room) encounterDone=$($fp.encounterDone) " +
        "exitsUnlocked=$($fp.exitsUnlocked) rewards=$($fp.rewards) roomSync=$((Read-TrioServerStatus $info).roomSync | ConvertTo-Json -Compress)")
}
