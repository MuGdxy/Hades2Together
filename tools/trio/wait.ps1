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
# Milestone conditions (M0 G14, docs/milestone.md; server state through `trio state get`):
#   textline=<name>       GameState.TextLinesRecord[name] is true (the stock records it when the line starts)
#   upgrade=<name>        GameState.WorldUpgrades[name] is true
#   resource <seat> <name> <op> <n>   that seat's wallet; seat 1 = GameState.Resources (the stock
#                         hero's) until per-seat wallets exist (perseat), other seats are refused
#   field <path> <op> <value>         any GameState / CurrentRun field (ops == != >= <= > <)
#   map=<name>            the server's current map, hub rooms included (CurrentHubRoom first)
#   guests=<map>          both guests on that map: local room, view room, aligned instance
#   credits=done|scroll|rolling|none   the end credits on the server and every guest window (M0 G13):
#                         done = true ending + each window's scroll ended; scroll = all scrolling;
#                         rolling = all in EndCredits01; none = the server elsewhere
#   flashback=on|back|none  the remembrance (M0 G12): on = the actor's window wears the form, the other
#                         windows' heroes hidden; none = every window's hero is itself
#   vote=<phase>          the server's exit vote phase (idle | voting)
#   presence <seat> <state>[/<reason>]  the server's seat presence (D080): online | suspect | offline,
#                         optionally with the reason of its last change (joined | heartbeat |
#                         heartbeat-timeout | closed | offline-msg); status.txt presence seat=<s>
# Dialogue conditions (D056/D057, docs/dialogue.md):
#   talk=<state>          server, any seat: idle (nobody talks) | playing | advance (a line waits for its talker)
#                         | choice (a choice line is open) | decided (a choice has its result)
#   talkline=<n>          server: some seat's dialogue shows its line number n
#   talkseat <seat> <state>  server: that seat's own dialogue (D063) is in that state (same states)
#   talkline <seat> <n>   server: that seat's dialogue shows its line n
#   talkview <seat> <n>   guest: that window draws a dialogue's line n (talkView shown=true n=<n>)
#   talkgather <state>    server (D066): none (no gathering) | waiting | talking | far (some seat awaited for that reason)
#   talklocal <seat> <state>  server (D075): that seat's private dialogue call: open | done | none (no open call)
#   talklocalview <seat> <state>  guest (D075): that window's private dialogue: playing | sent (ended, reported)
# Guardian conditions (M0 G8/G9, docs/milestone.md section 7; tools/trio/boss.ps1):
#   boss <field> <op> <value> [--unit <sel>]   a field of the guardian's unit row (stage, hp, pct,
#                         dead, phase, invulnerable, spawnedDone ...), else of the room row (completed,
#                         exitsUnlocked, cleared ...), else of the screen row (runClear)

# D080: the server's presence row of one seat (status.txt presence seat=<s> ...), or $null.
function Get-TrioPresence($Info, [int]$Seat) {
    foreach ($line in ((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n")) {
        if ($line -cmatch "\Apresence seat=$Seat ") { return Read-DualFields $line }
    }
    return $null
}

function Read-TrioServerStatus($Info) {
    $text = Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt"
    $lines = [ordered]@{}
    foreach ($line in ($text -split "\r?\n")) {
        if ($line -cmatch '\A(roomSync|exitVote|exitLast|talk|talkCurrent|talkLine|talkLast|talkLastLine|talkPending|talkStock) ') { $lines[$Matches[1]] = Read-DualFields $line }
    }
    return $lines
}

# D063: the server's dialogue rows of one seat (talkCurrent/talkLine/talkLast/talkLastLine seat=<s>).
function Get-TrioTalkSeat($Info, [int]$Seat) {
    $rows = [ordered]@{}
    foreach ($line in ((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n")) {
        if ($line -cmatch "\A(talkCurrent|talkLine|talkLast|talkLastLine) seat=$Seat ") { $rows[$Matches[1]] = Read-DualFields $line }
    }
    return $rows
}

# The server's gathering row (D066): talkGather active=... wait=1:ok,2:far ...
function TalkGatherLine($Info) {
    foreach ($line in ((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n")) {
        if ($line -cmatch '\AtalkGather ') { return $line }
    }
    return 'talkGather none'
}

# The state of one seat's dialogue: idle | playing | advance | choice | decided (D063).
function Test-TrioTalkState($Rows, [string]$State) {
    $line = $Rows.talkLine
    switch -CaseSensitive ($State) {
        'idle' { return -not $Rows.talkCurrent }
        'playing' { return [bool]$Rows.talkCurrent }
        'advance' { return [bool]($line -and $line.wait -ceq 'advance') }
        'choice' { return [bool]($line -and $line.wait -ceq 'choice' -and $line.result -ceq 'none') }
        'decided' { return [bool](($line -and $line.result -and $line.result -cne 'none') -or ($Rows.talkLastLine -and $Rows.talkLastLine.result -cne 'none')) }
    }
    return $false
}

# The authority's last dialogue request of a seat (talkRequest seat=<s> n= op= status= why=), or $null.
function Get-TrioTalkRequest($Info, [int]$Seat) {
    foreach ($line in ((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n")) {
        if ($line -cmatch "\AtalkRequest seat=$Seat ") { return Read-DualFields $line }
    }
    return $null
}

# One `reward list <seat>` round trip through the server's control queue.
function Invoke-TrioRewardList($Info, [int]$Seat, [int]$TimeoutMs = 1500) { return Invoke-TrioControl $Info "reward list $Seat" $TimeoutMs }

# One control line (h2t.ps1 command syntax) with a request token through the
# server's commands.txt; the reply is the OK/ERR line with the token and its rows.
# D079: the reply line is the completion signal. TimeoutMs only guards a server that is gone:
# actions pass 30 s; a `trio wait` condition passes a short one (no reply = not met yet, the
# wait polls again until its own deadline). A sharing violation on commands.txt is retried.
function Invoke-TrioControl($Info, [string]$Line, [int]$TimeoutMs = 1500) {
    $profile = Get-TrioProfile $Info 'server'
    $req = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $sent = $false
    while (!$sent) {
        try {
            $stream = [IO.File]::Open("$profile\commands.txt", [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try { $bytes = [Text.Encoding]::UTF8.GetBytes("$Line req=$req`n"); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            $sent = $true
        } catch [IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { return [ordered]@{ ok = $false; header = "could not write commands.txt: $($_.Exception.Message)"; rows = @() } }
            Start-Sleep -Milliseconds 20
        }
    }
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

# One server state readback (path or view) as text: true, false, nil, a number, a name, {..}.
function Get-TrioStateValue($Info, [string]$Path) {
    $r = Invoke-TrioState $Info "get $Path"
    if (!$r.ok) { throw "trio state get $Path`: $($r.header)" }
    return (ConvertFrom-TrioStateRows $r.rows)[$Path]
}

# value <op> expected; numbers compare as numbers, everything else as text (== and != only).
# A missing record (nil) counts as 0 for a numeric comparison.
function Test-TrioCompare([string]$Value, [string]$Op, [string]$Expected) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $style = [Globalization.NumberStyles]::Float
    $a = 0.0; $b = 0.0
    $isNumber = [double]::TryParse($Expected, $style, $inv, [ref]$b)
    $numeric = $isNumber -and ([double]::TryParse($Value, $style, $inv, [ref]$a) -or ($Value -ceq 'nil' -and $Op -cnotin '==', '!='))
    if ($numeric) {
        switch ($Op) { '==' { return $a -eq $b } '!=' { return $a -ne $b } '>=' { return $a -ge $b } '<=' { return $a -le $b } '>' { return $a -gt $b } '<' { return $a -lt $b } }
    }
    if ($Op -ceq '==') { return $Value -ceq $Expected }
    if ($Op -ceq '!=') { return $Value -cne $Expected }
    return $false
}

function Test-TrioCondition($Info, [string]$Kind, $Arg, $Start) {
    switch -CaseSensitive ($Kind) {
        'textline' { $v = Get-TrioStateValue $Info "GameState.TextLinesRecord.$Arg"; return @(($v -ceq 'true'), "TextLinesRecord.$Arg=$v") }
        'upgrade' { $v = Get-TrioStateValue $Info "GameState.WorldUpgrades.$Arg"; return @(($v -ceq 'true'), "WorldUpgrades.$Arg=$v") }
        'field' { $v = Get-TrioStateValue $Info $Arg[0]; return @((Test-TrioCompare $v $Arg[1] $Arg[2]), "$($Arg[0])=$v") }
        'boss' { return Test-TrioBossCondition $Info $Arg }
        'resource' {
            $v = Get-TrioStateValue $Info "GameState.Resources.$($Arg[1])"
            return @((Test-TrioCompare $v $Arg[2] $Arg[3]), "seat$($Arg[0]) $($Arg[1])=$v")
        }
        'map' { $v = Get-TrioStateValue $Info 'map'; return @(($v -ceq $Arg), "map=$v") }
        'credits' {
            # M0 G13 (docs/story.md §3): the server's view (done = PlayedTrueEnding, rolling = in EndCredits01)
            # and its credits row (ph), and every guest window's own credits (view-status storyCredits /
            # storyCreditsLast: local = room | scrolling | ended). done: the true ending on the server and
            # every window's scroll ran to its end; scroll: the server scrolls and every window scrolls;
            # rolling: every window presents the room; none: the server is elsewhere.
            $v = Get-TrioStateValue $Info 'credits'
            $row = @(((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n") | Where-Object { $_ -cmatch '\Acredits n=' })[0]
            $ph = (Read-DualFields "$row").ph
            $guests = @($script:TrioGuests | ForEach-Object {
                $view = Get-DualViewStatus $Info $_
                $cur = if ($view) { $view.storyCredits } else { $null }
                $last = if ($view) { $view.storyCreditsLast } else { $null }
                [pscustomobject]@{ name = $_; cur = $(if ($cur) { [string]$cur.local } else { '' }); last = $(if ($last) { [string]$last.local } else { '' });
                    spawned = $(if ($cur -and $cur.local) { "$($cur.spawned)/$($cur.of)" } elseif ($last) { "$($last.spawned)/$($last.of)" } else { '-' }) }
            })
            $text = "credits=$v ph=$ph " + (($guests | ForEach-Object { "$($_.name):cur=$($_.cur):last=$($_.last):spawned=$($_.spawned)" }) -join ' ')
            $met = switch -CaseSensitive ($Arg) {
                'done' { $v -ceq 'done' -and @($guests | Where-Object { $_.cur -ceq 'ended' -or $_.last -ceq 'ended' }).Count -eq $guests.Count }
                'scroll' { $ph -ceq 'scroll' -and @($guests | Where-Object { $_.cur -ceq 'scrolling' }).Count -eq $guests.Count }
                'rolling' { $v -ceq 'rolling' -and @($guests | Where-Object { $_.cur -cin 'room', 'scrolling', 'ended' }).Count -eq $guests.Count }
                default { $v -ceq $Arg }
            }
            return @([bool]$met, $text)
        }
        'flashback' {
            # M0 G12 (docs/story.md §2): the server's flashback row (state=on|back|none, by=<actor>) and every
            # window's own hero (view-status storyFlashback own=form|hidden|self): on = the actor's window
            # wears the form and every other window's hero is hidden; none = every window's hero is itself.
            $row = @(((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n") | Where-Object { $_ -cmatch '\Aflashback state=' })[0]
            $f = Read-DualFields "$row"
            $states = @($script:TrioGuests | ForEach-Object {
                $view = Get-DualViewStatus $Info $_
                [pscustomobject]@{ seat = [int]($_ -replace '\D', ''); own = $(if ($view -and $view.storyFlashback) { [string]$view.storyFlashback.own } else { '' }) }
            })
            $text = "server state=$($f.state) by=$($f.by) hidden=$($f.hidden) " + (($states | ForEach-Object { "guest$($_.seat):own=$($_.own)" }) -join ' ')
            $met = switch -CaseSensitive ($Arg) {
                'on' { $f.state -ceq 'on' -and @($states | Where-Object { $_.own -ceq $(if ([string]$_.seat -ceq [string]$f.by) { 'form' } else { 'hidden' }) }).Count -eq $states.Count }
                'none' { $f.state -ceq 'none' -and @($states | Where-Object { $_.own -ceq 'self' }).Count -eq $states.Count }
                default { $f.state -ceq $Arg }
            }
            return @([bool]$met, $text)
        }
        'talk' {
            $st = Read-TrioServerStatus $Info
            $phase = [string]$st.talk.phase
            $seats = @(([string]$st.talk.seats) -split ',' | Where-Object { $_ -cmatch '\A\d+\z' })
            if ($Arg -ceq 'idle') { return @(($phase -ceq 'idle'), "talk phase=$phase seats=$($st.talk.seats)") }
            if ($Arg -ceq 'playing') { return @(($phase -ceq 'playing'), "talk phase=$phase seats=$($st.talk.seats)") }
            $all = @(1, 2, 3, 4)
            $hits = @($all | Where-Object { Test-TrioTalkState (Get-TrioTalkSeat $Info $_) $Arg })
            return @(($hits.Count -gt 0), "talk phase=$phase seats=$($st.talk.seats) $Arg=$($hits -join ',')")
        }
        'talkline' {
            if ($Arg -cmatch ':') {
                $seat, $n = $Arg -split ':', 2
                $rows = Get-TrioTalkSeat $Info ([int]$seat)
                $line = $rows.talkLine
                return @(([bool]($line -and $line.n -ceq $n)), "seat $seat talkLine n=$($line.n) wait=$($line.wait) key=$($line.key)")
            }
            $lines = @(((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n") | Where-Object { $_ -cmatch '\AtalkLine ' } | ForEach-Object { Read-DualFields $_ })
            $hit = @($lines | Where-Object { $_.n -ceq $Arg }).Count -gt 0
            return @($hit, (($lines | ForEach-Object { "seat $($_.seat) n=$($_.n) key=$($_.key)" }) -join '; '))
        }
        'talkgather' {
            $line = TalkGatherLine $Info
            $f = Read-DualFields $line
            $active = $f.active -ceq 'true'
            $met = switch -CaseSensitive ($Arg) {
                'none' { -not $active }
                'waiting' { $active }
                default { $active -and ([string]$f.wait -cmatch "(\A|,)\d+:$Arg(,|\z)") }
            }
            return @([bool]$met, $line)
        }
        'talkseat' {
            $seat, $state = $Arg -split ':', 2
            $rows = Get-TrioTalkSeat $Info ([int]$seat)
            $line = $rows.talkLine
            return @((Test-TrioTalkState $rows $state), "seat $seat current=$([bool]$rows.talkCurrent) n=$($line.n) wait=$($line.wait) key=$($line.key) votes=$($line.votes) result=$($line.result) reason=$($line.reason) last=$($rows.talkLastLine.result)")
        }
        'talklocal' {
            $seat, $state = $Arg -split ':', 2
            $rows = @(((Read-DualText "$(Get-TrioProfile $Info 'server')\status.txt") -split "\r?\n") | Where-Object { $_ -cmatch "\AtalkLocal id=\d+ seat=$seat " } | ForEach-Object { Read-DualFields $_ })
            $last = if ($rows.Count) { $rows[-1] } else { $null }
            $open = @($rows | Where-Object { $_.state -ceq 'open' }).Count -gt 0
            $met = switch -CaseSensitive ($state) {
                'open' { $open }
                'done' { -not $open -and $last -and $last.state -ceq 'done' }
                'none' { -not $open }
            }
            return @([bool]$met, $(if ($last) { "talkLocal id=$($last.id) name=$($last.name) state=$($last.state) v=$($last.v) effects=$($last.effects)" } else { 'talkLocal none' }))
        }
        'talklocalview' {
            $seat, $state = $Arg -split ':', 2
            $view = Get-DualViewStatus $Info "guest$seat"
            $t = $view.talkLocalView
            $met = switch -CaseSensitive ($state) {
                'playing' { $t -and $t.playing -ceq 'true' }
                'sent' { $t -and $t.playing -ceq 'false' -and $t.state -ceq 'sent' }
            }
            return @([bool]$met, "talkLocalView playing=$($t.playing) id=$($t.id) name=$($t.name) state=$($t.state) ops=$($t.ops) v=$($t.v)")
        }
        'talkview' {
            $seat, $n = $Arg -split ':', 2
            $view = Get-DualViewStatus $Info "guest$seat"
            $t = $view.talkView
            return @(([bool]($t -and $t.shown -ceq 'true' -and $t.n -ceq $n)), "talkView shown=$($t.shown) n=$($t.n) key=$($t.key) choices=$($t.choices) votes=$($t.votes)")
        }
        'presence' {
            $seat, $want = $Arg -split ':', 2
            $state, $reason = $want -split '/', 2
            $row = Get-TrioPresence $Info ([int]$seat)
            $met = $row -and $row.state -ceq $state -and (!$reason -or $row.reason -ceq $reason)
            return @([bool]$met, $(if ($row) { "presence seat=$seat state=$($row.state) reason=$($row.reason) gap=$($row.gap) maxGap=$($row.maxGap) transitions=$($row.transitions) trail=$($row.trail)" } else { "presence seat=$seat none" }))
        }
        'vote' {
            $phase = [string](Read-TrioServerStatus $Info).exitVote.phase
            return @(($phase -ceq $Arg), "exitVote phase=$phase")
        }
        'guests' {
            $facts = @($script:TrioGuests | ForEach-Object { Get-TrioGuestFacts $Info $_ })
            # A guest in the Crossroads local mode (D068) is on the map its own hub load reached.
            $on = @($facts | Where-Object { ($_.localRoom -ceq $Arg -and $_.viewRoom -ceq $Arg -and $_.alignedInst -and $_.alignedInst -ceq $_.viewInst) -or
                ($_.hubMode -ceq 'local' -and $_.hubLocalMap -ceq $Arg) }).Count
            return @(($on -eq $facts.Count), (($facts | ForEach-Object { "local=$($_.localRoom) view=$($_.viewRoom) inst=$($_.viewInst)/$($_.alignedInst) hub=$($_.hubMode):$($_.hubLocalMap)" }) -join '; '))
        }
    }
    return Test-TrioServerCondition $Info $Kind $Arg $Start
}

function Test-TrioServerCondition($Info, [string]$Kind, [string]$Arg, $Start) {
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
        'config' {
            # Guest readback (pred2): the local hero matches the seat's configuration (ownConfig match=match)
            # and, with a name, has that weapon/trait (-name: no longer has it).
            $seat, $name = $Arg -split ':', 2
            $view = Get-DualViewStatus $Info "guest$seat"
            $c = $view.ownConfig
            $have = "$($c.localWeapon),$($c.localTraits)"
            $named = if (!$name) { $true } elseif ($name.StartsWith('-')) { $have -cnotmatch "(\A|,)$([regex]::Escape($name.Substring(1)))(:|,|\z)" } else { $have -cmatch "(\A|,)$([regex]::Escape($name))(:|,|\z)" }
            return @(([bool]($c -and $c.match -ceq 'match' -and $c.appliedV -ceq $c.v -and $named)), "v=$($c.v) appliedV=$($c.appliedV) match=$($c.match) weapon=$($c.localWeapon) traits=$($c.localTraits)")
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
    $usage = 'Use trio wait room=<map> | barrier=<phase> | cleared | reward | menu <seat> | door=unlocked | seat-ready <seat> | idle <seat> | config <seat> [<name>|-<name>] | exit=<go|void|timeout> [--after unixSeconds] ' +
        '| textline=<name> | upgrade=<name> | map=<name> | guests=<map> | dialogue=idle|playing | talk=idle|playing|advance|choice|decided | talkline=<n> | talkseat <seat> <state> | talkgather none|waiting|talking|far | talkline <seat> <n> | talkview <seat> <n> | talklocal <seat> open|done|none | talklocalview <seat> playing|sent | credits=done|scroll|rolling|none | flashback=on|back|none | vote=<phase> | presence <seat> online|suspect|offline[/<reason>] | resource <seat> <name> <op> <n> | field <path> <op> <value> ' +
        '| boss <field> <op> <value> [--unit <sel>] [--timeout s].'
    if (!$rest.Count -or $timeout -le 0 -or $timeout -gt 3600) { throw $usage }
    $kind = $null; $arg = $null
    $ops = '==', '!=', '>=', '<=', '>', '<'
    if ($rest[0] -cmatch '\A(room|barrier|door|exit|textline|upgrade|map|guests|dialogue|credits|flashback|vote|talk|talkline)=([A-Za-z0-9_]+)\z' -and $rest.Count -eq 1) { $kind = $Matches[1]; $arg = $Matches[2] }
    elseif ($rest[0] -ceq 'talkview' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and $rest[2] -cmatch '\A\d{1,5}\z') { $kind = 'talkview'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'talkline' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and $rest[2] -cmatch '\A\d{1,5}\z') { $kind = 'talkline'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'presence' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and
        $rest[2] -cmatch '\A(online|suspect|offline)(/(joined|heartbeat|heartbeat-timeout|closed|offline-msg))?\z') { $kind = 'presence'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'talkgather' -and $rest.Count -eq 2 -and $rest[1] -cin 'none', 'waiting', 'talking', 'far') { $kind = 'talkgather'; $arg = $rest[1] }
    elseif ($rest[0] -ceq 'talklocal' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and $rest[2] -cin 'open', 'done', 'none') { $kind = 'talklocal'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'talklocalview' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and $rest[2] -cin 'playing', 'sent') { $kind = 'talklocalview'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'talkseat' -and $rest.Count -eq 3 -and $rest[1] -cmatch '\A[1-4]\z' -and $rest[2] -cin 'idle', 'playing', 'advance', 'choice', 'decided') { $kind = 'talkseat'; $arg = "$($rest[1]):$($rest[2])" }
    elseif ($rest[0] -ceq 'field' -and $rest.Count -eq 4 -and $rest[1] -cmatch '\A(GameState|CurrentRun)[A-Za-z0-9_.\[\]"-]*\z' -and $ops -ccontains $rest[2] -and $rest[3] -cmatch '\A[A-Za-z0-9_.\-]+\z') {
        $kind = 'field'; $arg = @($rest[1], $rest[2], $rest[3])
    }
    elseif ($rest[0] -ceq 'resource' -and $rest.Count -eq 5 -and $rest[2] -cmatch '\A[A-Za-z0-9_]+\z' -and $ops -ccontains $rest[3] -and $rest[4] -cmatch '\A-?\d+(\.\d+)?\z') {
        # Per-seat wallets (D058) are the perseat task; until then only seat 1 has one: the stock GameState.Resources.
        if ($rest[1] -cne '1') { throw "trio wait resource: seat $($rest[1]) has no wallet yet (per-seat wallets: perseat); seat 1 reads GameState.Resources." }
        $kind = 'resource'; $arg = @($rest[1], $rest[2], $rest[3], $rest[4])
    }
    elseif ($rest[0] -ceq 'boss' -and $rest.Count -in 4, 6 -and $rest[1] -cmatch '\A[A-Za-z]\w{0,40}\z' -and $ops -ccontains $rest[2] -and $rest[3] -cmatch '\A[A-Za-z0-9_.:,\-]+\z' -and
        ($rest.Count -eq 4 -or ($rest[4] -ceq '--unit' -and $rest[5] -cmatch '\A[A-Za-z0-9_]{1,64}\z'))) {
        $kind = 'boss'; $arg = @($rest[1], $rest[2], $rest[3], $(if ($rest.Count -eq 6) { $rest[5] } else { $null }))
    }
    elseif ($rest[0] -cin 'cleared', 'reward' -and $rest.Count -eq 1) { $kind = $rest[0] }
    elseif ($rest[0] -cin 'menu', 'seat-ready', 'idle' -and $rest.Count -eq 2 -and $rest[1] -cmatch '\A[1-4]\z') { $kind = $rest[0]; $arg = $rest[1] }
    elseif ($rest[0] -ceq 'config' -and $rest.Count -in 2, 3 -and $rest[1] -cmatch '\A[1-4]\z' -and ($rest.Count -eq 2 -or $rest[2] -cmatch '\A-?[A-Za-z0-9_]{1,64}\z')) {
        $kind = 'config'; $arg = if ($rest.Count -eq 3) { "$($rest[1]):$($rest[2])" } else { $rest[1] }
    }
    if (!$kind -or ($kind -ceq 'door' -and $arg -cne 'unlocked') -or ($kind -ceq 'exit' -and $arg -cnotin 'go', 'void', 'timeout') -or
        ($kind -ceq 'dialogue' -and $arg -cnotin 'idle', 'playing') -or ($kind -ceq 'talk' -and $arg -cnotin 'idle', 'playing', 'advance', 'choice', 'decided') -or
        ($kind -ceq 'talkline' -and $arg -cnotmatch '\A(\d:)?\d{1,5}\z') -or ($kind -ceq 'credits' -and $arg -cnotin 'done', 'scroll', 'rolling', 'none') -or
        ($kind -ceq 'flashback' -and $arg -cnotin 'on', 'back', 'none')) { throw $usage }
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
