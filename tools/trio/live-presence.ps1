# Test-only live readback of seat presence (D080, docs/trio.md "在线状态"). Run it inside the lock:
#   h2t.ps1 trio run --owner presence --expect 25m --cmd "& .\tools\trio\live-presence.ps1 -Out <dir>"
# Every case is pre-state -> one action -> polled post-state readback (D035/D053), no fixed sleeps:
#   freeze: pre  both seats in a cleared combat room, seat 1 took the reward, door unlocked;
#           act  trio crash 2 freeze (guest2's process suspended: socket open, nothing sent);
#           read seat 2 suspect then offline, reason heartbeat-timeout; representative; the server
#                closed the connection; then one exit vote by seat 1 is decided without seat 2
#                (go, all confirmed) and the next room's barrier does not wait for seat 2;
#           end  guest2 killed, trio recover, seat 2 online again.
#   kill:   pre  both online; act trio crash 2 kill (no goodbye); read offline at once, reason closed; recover.
#   leave:  pre  both online; act trio net 2 leave; read offline at once, reason closed; rejoin.
#   load:   pre  cleared room, reward taken, door unlocked; act seat 1 starts the exit and nobody else
#           answers: at the deadline (trio package exitVoteSeconds = 1) both heroes go through the door
#           and both guests load the next room; read neither seat left online (transitions unchanged) and the
#           arrival gaps during the room change (longGaps) stay under presenceSuspectSeconds.
# The whole run is recorded (D042).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Map = 'F_Combat01', [string]$Label = 'presence',
    [string[]]$Cases = @('freeze', 'kill', 'leave', 'load'))
$ErrorActionPreference = 'Stop'
$h2t = "$PSScriptRoot\..\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\steps.jsonl"
$script:LastText = $null
function Step([string]$Name, [string[]]$Arguments) {
    $began = [DateTime]::UtcNow
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $row = [ordered]@{ step = $Name; args = ($Arguments -join ' '); code = $code; ms = [int]([DateTime]::UtcNow - $began).TotalMilliseconds; at = $began.ToString('o') }
    [IO.File]::AppendAllText($log, (($row | ConvertTo-Json -Compress) + "`n"))
    [IO.File]::WriteAllText("$Out\$Name.json", $text)
    $script:LastText = $text
    Write-Output ("{0,-24} code={1} ms={2}" -f $Name, $code, $row.ms)
    if ($code -ne 0) { throw "$Name failed: $text" }
}
function Json { return $script:LastText | ConvertFrom-Json }
function Seat($View, [int]$N) { return $View.seats."seat$N" }
$checks = [System.Collections.Generic.List[object]]::new()
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    $checks.Add([ordered]@{ check = $Name; ok = $Ok; detail = $Detail })
    Write-Output ("CHECK {0,-40} {1} {2}" -f $Name, $(if ($Ok) { 'ok' } else { 'FAIL' }), $Detail)
}

# Pre-state of a cleared room with seat 1's reward taken and the door unlocked (as live-parity).
function ClearedRoomWithDoor([string]$Tag) {
    Step "$Tag-reward" @('wait', 'reward', '--timeout', '30')
    $rewardId = (Json).value
    Step "$Tag-take" @('reward', 'take', '1', "$rewardId")
    Step "$Tag-menu" @('wait', 'menu', '1', '--timeout', '90')
    Step "$Tag-list" @('reward', 'list', '1')
    $option = @((Json).rows | Where-Object { $_ -cmatch '\Aoption name=' } | ForEach-Object { ($_ -split ' ')[1].Substring(5) })[0]
    if ($option) { Step "$Tag-choose" @('reward', 'choose', '1', "$option") }
    Step "$Tag-door" @('wait', 'door=unlocked', '--timeout', '30')
    Step "$Tag-nextroom" @('door', $Map)
}

# Polls `trio net <seat>` until the server's barrier runs in a new room instance.
function WaitNewRoom([string]$Tag, $Inst, [int]$Seconds) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    $i = 0
    do {
        $i++
        Step "$Tag-room$i" @('net', '1')
        $sync = (Json).roomSync
        if ($sync -and "$($sync.inst)" -cne "$Inst" -and $sync.phase -ceq 'running') { return $sync }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "$Tag`: no new running room within $Seconds s."
}

$recording = $false
try {
    Step 'status-before' @('status')
    Step 'config' @('config')
    Step 'record-start' @('record', 'start', $Label); $recording = $true

    Step 'enter' @('enter', $Map)
    Step 'barrier' @('wait', 'barrier=running', '--timeout', '30')
    Step 'god' @('god', 'all', 'lock')
    Step 'clear' @('env', 'clear')
    Step 'checkpoint' @('checkpoint', 'save', 'presenceCleared')

    # ---------------------------------------------------------- freeze ----
    if ($Cases -contains 'freeze') {
    ClearedRoomWithDoor 'freeze'
    Step 'freeze-pre' @('presence')
    $pre = Json
    Check 'freeze pre: both online' ((Seat $pre 1).state -ceq 'online' -and (Seat $pre 2).state -ceq 'online') "representative=$($pre.representative)"
    Step 'freeze-act' @('crash', '2', 'freeze')
    $frozenAt = [double](Json).at
    Step 'freeze-suspect' @('wait', 'presence', '2', 'suspect/heartbeat-timeout', '--timeout', '15')
    $suspectMs = (Json).ms
    Step 'freeze-offline' @('wait', 'presence', '2', 'offline/heartbeat-timeout', '--timeout', '25')
    $offlineMs = (Json).ms
    Step 'freeze-post' @('presence')
    $post = Json
    $s2 = Seat $post 2
    Check 'freeze: seat 2 suspect -> offline (heartbeat-timeout)' ($s2.state -ceq 'offline' -and $s2.reason -ceq 'heartbeat-timeout' -and
        $s2.trail -cmatch 'suspect:heartbeat-timeout,offline:heartbeat-timeout\z') "trail=$($s2.trail) suspectAfterMs=$suspectMs offlineAfterMoreMs=$offlineMs last=$($s2.last) frozenAt=$frozenAt"
    Check 'freeze: seat 1 untouched' ((Seat $post 1).state -ceq 'online' -and (Seat $post 1).transitions -eq (Seat $pre 1).transitions) "seat1 transitions=$((Seat $post 1).transitions)"
    Check 'freeze: representative = lowest online seat' ("$($post.representative)" -ceq '1') "before=$($pre.representative) after=$($post.representative) online=$($post.config.online)"
    Step 'freeze-net' @('net', '2')
    $net = Json
    Check 'freeze: server closed the connection (heartbeat timeout)' (!$net.server -and "$($net.netClosed)" -cmatch "(\A|,)2:\d+:heartbeat_timeout@") "netClosed=$($net.netClosed)"
    Step 'freeze-vote' @('exit', '1', 'start')
    $startedAt = [regex]::Match(((Json).reply), 'at=([0-9.]+)').Groups[1].Value
    Step 'freeze-vote-result' @('wait', 'exit=go', '--after', $startedAt, '--timeout', '20')
    Check 'freeze: exit vote does not wait for seat 2' ("$((Json).value)" -cmatch 'result=go' -and "$((Json).value)" -cmatch 'reason=all_confirmed') "$((Json).value)"
    $newRoom = WaitNewRoom 'freeze' $net.roomSync.inst 60
    Check 'freeze: next room barrier released without seat 2' ("$($newRoom.ready)" -notmatch '(\A|,)2@' -and "$($newRoom.timedOut)" -cne 'true') "roomSync ready=$($newRoom.ready) wait=$($newRoom.wait) timedOut=$($newRoom.timedOut) reason=$($newRoom.reason)"
    Step 'freeze-end-kill' @('crash', '2', 'kill')
    Step 'freeze-end-recover' @('recover')
    Step 'freeze-end-online' @('wait', 'presence', '2', 'online/joined', '--timeout', '120')
    }

    # ------------------------------------------------------------ kill ----
    if ($Cases -contains 'kill') {
    Step 'kill-pre' @('presence')
    Check 'kill pre: seat 2 online' ((Seat (Json) 2).state -ceq 'online') ''
    Step 'kill-act' @('crash', '2', 'kill')
    Step 'kill-offline' @('wait', 'presence', '2', 'offline/closed', '--timeout', '5')
    $killMs = (Json).ms
    Step 'kill-post' @('presence')
    $k = Seat (Json) 2
    Check 'kill: offline at once (closed)' ($k.state -ceq 'offline' -and $k.reason -ceq 'closed' -and $killMs -lt 2000) "afterMs=$killMs trail=$($k.trail)"
    Step 'kill-end-recover' @('recover')
    Step 'kill-end-online' @('wait', 'presence', '2', 'online/joined', '--timeout', '120')
    }

    # ----------------------------------------------------------- leave ----
    if ($Cases -contains 'leave') {
    Step 'leave-pre' @('presence')
    Step 'leave-act' @('net', '2', 'leave')
    Step 'leave-offline' @('wait', 'presence', '2', 'offline/closed', '--timeout', '2')
    $leaveMs = (Json).ms
    Step 'leave-post' @('presence')
    $l = Seat (Json) 2
    Check 'leave: offline at once (closed)' ($l.state -ceq 'offline' -and $l.reason -ceq 'closed') "waitMs=$leaveMs trail=$($l.trail)"
    Step 'leave-end-rejoin' @('net', '2', 'rejoin')
    Step 'leave-end-online' @('wait', 'presence', '2', 'online/joined', '--timeout', '20')
    }

    # ------------------------------------------------------------ load ----
    if ($Cases -contains 'load') {
    Step 'load-restore' @('reset', 'presenceCleared')
    Step 'load-god' @('god', 'all', 'lock')
    ClearedRoomWithDoor 'load'
    Step 'load-net' @('net', '1')
    $inst = (Json).roomSync.inst
    Step 'load-pre' @('presence')
    $lp = Json
    Step 'load-vote' @('exit', '1', 'start')
    $startedAt = [regex]::Match(((Json).reply), 'at=([0-9.]+)').Groups[1].Value
    Step 'load-vote-result' @('wait', 'exit=timeout', '--after', $startedAt, '--timeout', '40')
    $loadRoom = WaitNewRoom 'load' $inst 60
    Step 'load-guests' @('wait', "guests=$Map", '--timeout', '30')
    Step 'load-post' @('presence')
    $la = Json
    $suspect = [double]$la.config.suspect
    foreach ($n in 1, 2) {
        $b = Seat $lp $n; $a = Seat $la $n
        $gaps = @("$($a.longGaps)" -split ',' | Where-Object { $_ -cmatch '\A[\d.]+:[\d.]+\z' } |
            ForEach-Object { $at, $gap = $_ -split ':'; [ordered]@{ at = [double]$at; gap = [double]$gap } } | Where-Object { $_.at -ge [double]$startedAt })
        $peak = if ($gaps.Count) { ($gaps | Measure-Object -Property gap -Maximum).Maximum } else { 0 }
        Check "load: seat $n never suspect during the room change" ($a.state -ceq 'online' -and $a.transitions -eq $b.transitions -and $peak -lt $suspect) `
            "transitions $($b.transitions)->$($a.transitions) longGapsSinceVote=$(($gaps | ForEach-Object { '{0:N3}' -f $_.gap }) -join ',') peak=$peak suspect=$suspect maxGap=$($a.maxGap) barrier ready=$($loadRoom.ready)"
    }
    }
    Step 'status-after' @('status')
} finally {
    if ($recording) { Step 'record-stop' @('record', 'stop') }
    [IO.File]::WriteAllText("$Out\checks.json", ($checks | ConvertTo-Json -Depth 4))
}
$failed = @($checks | Where-Object { !$_.ok })
Write-Output "checks: $($checks.Count - $failed.Count) ok, $($failed.Count) failed"
if ($failed.Count) { exit 1 }
