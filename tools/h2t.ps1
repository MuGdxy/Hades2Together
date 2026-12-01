# Local control page for a running Hades II with this mod loaded.
#   .\tools\h2t.ps1
# Then open http://127.0.0.1:27779/
#
# Commands can also be queued without the page:
#   .\tools\h2t.ps1 player add
#   .\tools\h2t.ps1 player add "Second Melinoe"
#   .\tools\h2t.ps1 player remove 2
#   .\tools\h2t.ps1 enter
#   .\tools\h2t.ps1 env kill-all
#   .\tools\h2t.ps1 reward list 1
#   .\tools\h2t.ps1 reward take 1 2000128
#   .\tools\h2t.ps1 reward choose 1 ApolloWeaponBoon
#   .\tools\h2t.ps1 exit start 1 [door] | exit confirm 2 | exit cancel 1 | exit status
#   .\tools\h2t.ps1 seatctx on | off | status | clear | integrity [seat] | representative lowest-live|<seat>
#   .\tools\h2t.ps1 input 1 0 0 Attack1
#   .\tools\h2t.ps1 help
#   .\tools\h2t.ps1 status

[CmdletBinding(PositionalBinding = $false)]
param(
    [int]$Port = 27779,
    [string[]]$Prerequisite,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Command
)

if ($PSBoundParameters.ContainsKey('Prerequisite') -and
    ($Command.Count -lt 2 -or $Command[0] -cne 'stage' -or $Command[1] -cne 'prepare')) {
    Write-Error '-Prerequisite only applies to stage prepare.'
    exit 2
}

$control = Join-Path $env:USERPROFILE "Hades2Together"
$commandsPath = Join-Path $control "commands.txt"
$statusPath = Join-Path $control "status.txt"
$lastReadOnlyStatus = ""
$campaignMilestones = $Command.Count -ge 2 -and $Command[0] -ceq 'campaign' -and $Command[1] -ceq 'milestones'
if (!$campaignMilestones -and (!$Command -or $Command[0] -cne 'profile')) {
    New-Item -ItemType Directory -Force -Path $control | Out-Null
}

function Add-ControlCommand([string]$Line, [string]$Path = $commandsPath) {
    if ($Line -match '[\r\n]') {
        throw 'Expected one command per line.'
    }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Line + [char]10)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally {
        $stream.Dispose()
    }
}

function Initialize-Playback {
    $sample = Join-Path (Split-Path $PSScriptRoot -Parent) "control\inputs.txt"
    $dest = Join-Path $control "inputs.txt"
    if (-not (Test-Path -LiteralPath $dest) -and (Test-Path -LiteralPath $sample)) {
        Copy-Item -LiteralPath $sample -Destination $dest
    }
}

function Test-MapName([string]$Name) {
    return $Name -cmatch '^[A-Za-z0-9_]+\z'
}

function Get-BoonCommand([string]$Seat, [string]$Opportunity, [string]$Option) {
    $ids = $Opportunity.Split('/')
    if ($ids.Count -ne 3 -or $Option -cnotmatch '\A[A-Za-z0-9_]{1,128}\z') { return }
    foreach ($id in (@($Seat) + $ids)) {
        if ($id -cnotmatch '\A[1-9][0-9]{0,15}\z' -or [long]$id -gt 9007199254740991) { return }
    }
    return "boon $Seat $Opportunity $Option"
}

# reward list <seat> | take <seat> <rewardId> | choose <seat> <option> (D037).
function Get-RewardCommand([string[]]$Words) {
    if ($Words.Count -lt 2 -or $Words[1] -cnotmatch '\A[1-9][0-9]{0,15}\z') { return }
    if ($Words[0] -ceq 'list' -and $Words.Count -eq 2) { return "reward list $($Words[1])" }
    if ($Words[0] -cin @('take', 'choose') -and $Words.Count -eq 3 -and $Words[2] -cmatch '\A[A-Za-z0-9_]{1,128}\z') {
        return "reward $($Words[0]) $($Words[1]) $($Words[2])"
    }
}

# Queue one reward command with a request token and wait for the game's reply
# in status.txt: the OK/ERR line carrying the token and its indented rows.
function Invoke-RewardCommand([string]$Line, [int]$TimeoutSeconds = 15) {
    $req = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    Add-ControlCommand "$Line req=$req"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $text = ''
        try { $text = [IO.File]::ReadAllText($statusPath) } catch [IO.IOException] { continue }
        $lines = $text -split "\r?\n"
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -cmatch "\A(OK|ERR) .* req=$req\z") {
                $ok = $Matches[1] -ceq 'OK'
                $reply = @($lines[$i])
                for ($j = $i + 1; $j -lt $lines.Count -and $lines[$j].StartsWith('  '); $j++) { $reply += $lines[$j] }
                return [pscustomobject]@{ ok = $ok; text = ($reply -join "`n") }
            }
        }
    }
    return [pscustomobject]@{ ok = $false; text = "ERR queued $Line req=$req; no reply within $TimeoutSeconds s (is the game polling?)" }
}

# The game rewrites status.txt on every poll; a read can land on a truncated
# file. Retry briefly before refusing a reward command.
function Wait-PollingAuthority([int]$Attempts = 20) {
    for ($i = 0; $i -lt $Attempts; $i++) {
        if (Test-PollingAuthority (Get-ControlStatus)) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

function Test-PollingAuthority([string]$Snapshot) {
    return ($Snapshot -cmatch '(?m)^control=polling\r?$' -and $Snapshot -cmatch '(?m)^OK role=serve(?:\+play)? players=')
}

function Get-ReadOnlyMode([string]$Snapshot) {
    if ($Snapshot -cmatch '\Acontrol=(observer|play)(?:\r?\n|\z)') { return $Matches[1] }
    if ($Snapshot -and 'control=play'.StartsWith($Snapshot, [StringComparison]::Ordinal)) { return 'play' }
    if ($Snapshot -and 'control=observer'.StartsWith($Snapshot, [StringComparison]::Ordinal)) { return 'observer' }
}

function Get-ControlStatus {
    $snapshot = ""
    try {
        $snapshot = [IO.File]::ReadAllText($statusPath).TrimEnd()
    } catch [IO.IOException] {
        # The game may be publishing a status update.
    }
    $mode = Get-ReadOnlyMode $snapshot
    if ($mode) {
        if ($snapshot -cmatch '\r?\nobserverStatus=complete\z') {
            $script:lastReadOnlyStatus = $snapshot.Substring(0, $snapshot.Length - $Matches[0].Length)
            return $script:lastReadOnlyStatus
        }
        if ($script:lastReadOnlyStatus -and
            ($snapshot -notmatch '\Acontrol=(observer|play)(?:\r?\n|\z)' -or
             (Get-ReadOnlyMode $script:lastReadOnlyStatus) -eq $mode)) {
            return $script:lastReadOnlyStatus
        }
        if ($mode -eq 'observer') {
            return "control=observer`nRead-only observer`nsnapshot=waiting"
        }
        return "control=play`nsnapshot=waiting"
    }
    if (-not $snapshot) {
        if ($script:lastReadOnlyStatus) { return $script:lastReadOnlyStatus }
        $snapshot = "control=waiting for game status"
    }
    $script:lastReadOnlyStatus = ""
    if (Test-Path -LiteralPath $commandsPath) {
        return "queue=waiting for game update`n$snapshot"
    }
    return $snapshot
}

. "$PSScriptRoot/stage-control.ps1"
. "$PSScriptRoot/profile-control.ps1"

if ($Command -and $Command.Count -gt 0) {
    foreach ($word in $Command) {
        if ($word -match '[\r\n]') {
            Write-Error "Expected single-line arguments."
            exit 2
        }
    }
    $head = $Command[0]
    $action = if ($Command.Count -ge 2) { $Command[1] } else { "" }
    if ($head -ceq 'profile') {
        try {
            $words = @($Command | Select-Object -Skip 1)
            Invoke-PrivateProfile $words | ConvertTo-Json -Depth 6
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'campaign') {
        try {
            if ($action -ceq 'help' -and $Command.Count -eq 2) {
                Write-Output 'campaign run <id> [main|epilogue] [--rooms <1..999>] | status <id> | report <id>'
                Write-Output 'campaign kill-player <id> <seat> [mapGeneration]'
                Write-Output 'campaign milestones [<id>] [--journal <directory>] [--segment <index.json>] [--prepared <milestone=directory>] [--json]'
                Write-Output 'Run defaults to epilogue. A room limit produces diagnostic evidence. Repeat the same run command to resume its still-live world.'
                Write-Output 'Milestones replays the journal and reads independent results without starting a stage or submitting actions.'
                exit 0
            }
            if ($action -ceq 'milestones') {
                $app = Get-CampaignPython
                $arguments = @($Command | Select-Object -Skip 2)
                & $app.python -B $app.runner milestones --store (Get-StageStore) @arguments
                exit $LASTEXITCODE
            }
            $id = $Command[2]
            if (-not (Test-StageId $id)) { throw 'Use h2t.ps1 campaign help. A valid stage ID is required.' }
            if ($action -ceq 'run') {
                if (Get-ReadOnlyMode (Get-ControlStatus)) { throw 'The current observer or play client is read-only.' }
                $app = Get-CampaignPython
                $store = Get-StageStore
                $arguments = @($Command | Select-Object -Skip 3)
                & $app.python -B $app.runner run $id --store $store @arguments
                exit $LASTEXITCODE
            }
            if ($action -ceq 'kill-player') {
                if (Get-ReadOnlyMode (Get-ControlStatus)) { throw 'The current observer or play client is read-only.' }
                if ($Command.Count -notin 4, 5 -or $Command[3] -cnotmatch '\A[1-4]\z') {
                    throw 'Use campaign kill-player <id> <seat> [mapGeneration].'
                }
                $app = Get-CampaignPython
                $arguments = @($Command | Select-Object -Skip 3)
                & $app.python -B $app.runner kill-player $id --store (Get-StageStore) @arguments
                exit $LASTEXITCODE
            }
            if ($Command.Count -ne 3 -or $action -cnotin @('status', 'report')) { throw 'Use h2t.ps1 campaign help.' }
            $result = Get-CampaignResult (Get-StageStore) $id
            if ($result.status -ceq 'none') { throw 'This ID has no automated campaign record.' }
            if ($action -ceq 'report') {
                if (-not $result.summary) { throw 'The runner has not published a report yet.' }
                Write-Output $result.summary
            } else {
                $result | ConvertTo-Json -Depth 8
            }
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'trace') {
        # Test-only: record or read a snapshot v2 trace (tools/trace, docs/view-protocol.md).
        try {
            . "$PSScriptRoot/trace/trace.ps1"
            $op = if ($Command.Count -ge 2) { $Command[1] } else { '' }
            if ($op -ceq 'record' -and $Command.Count -in 4, 5) {
                $seat = if ($Command.Count -eq 5) { $Command[4] } else { '2' }
                Invoke-TraceRecord $Command[2] $Command[3] $seat
            } elseif ($op -ceq 'info' -and $Command.Count -eq 3) {
                Invoke-TraceInfo $Command[2]
            } else {
                throw 'usage: h2t.ps1 trace record <seconds> <out> [seat] | trace info <file>'
            }
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'dual') {
        # Test-only: authority and guest Hades II on this machine (tools/dual).
        try {
            . "$PSScriptRoot/dual/dual.ps1"
            Invoke-DualAction @($Command | Select-Object -Skip 1) | ConvertTo-Json -Depth 6
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'record') {
        # Test-only: OBS recording of the dual package windows (tools/media, docs/media.md).
        try {
            . "$PSScriptRoot/media/record.ps1"
            Invoke-RecordAction @($Command | Select-Object -Skip 1) | ConvertTo-Json -Depth 8
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'view') {
        # Test-only: guest view replay, status and capture (tools/trace, docs/guest-view.md).
        try {
            . "$PSScriptRoot/trace/view.ps1"
            Invoke-ViewAction @($Command | Select-Object -Skip 1) | ConvertTo-Json -Depth 8
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'seatctx') {
        # D047 seat context (tools/seatctx, docs/seat-context.md): the authority control queue.
        try {
            . "$PSScriptRoot/seatctx/seatctx.ps1"
            $result = Invoke-SeatContextAction @($Command | Select-Object -Skip 1) $control
            $result | ConvertTo-Json -Depth 8
            if (!$result.ok) { exit 1 }
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'exit') {
        # D039 cross-room exit vote (tools/exit, docs/exit-vote.md): host seat via
        # the control queue, a guest seat via its own client.
        try {
            . "$PSScriptRoot/exit/exit.ps1"
            $result = Invoke-ExitAction @($Command | Select-Object -Skip 1) $control
            $result | ConvertTo-Json -Depth 8
            if (($result.Contains('ok') -and !$result.ok) -or ($result.Contains('accepted') -and !$result.accepted)) { exit 1 }
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'trio') {
        # Test-only: the shared resident server + two guests (tools/trio, docs/trio.md).
        try {
            . "$PSScriptRoot/trio/trio.ps1"
            $trioResult = Invoke-TrioAction @($Command | Select-Object -Skip 1)
            $trioResult | ConvertTo-Json -Depth 8
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        # trio run ends with its command's exit code.
        if ($trioResult -is [Collections.IDictionary] -and $trioResult.Contains('exitCode') -and $trioResult.exitCode) { exit [int]$trioResult.exitCode }
        exit 0
    }
    if ($head -ceq 'bots') {
        # Test-only: two seats chase and hit different enemies (tools/bots, docs/bots.md).
        try {
            . "$PSScriptRoot/bots/bots.ps1"
            Invoke-BotsAction @($Command | Select-Object -Skip 1) | ConvertTo-Json -Depth 8
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -ceq 'stage') {
        try {
            if ($Command.Count -lt 2) { throw 'Use h2t.ps1 stage help.' }
            if ($action -ceq 'help' -and $Command.Count -eq 2) {
                Write-Output 'stage list | prepare <id> <preset> [variant] [-Prerequisite <entries>] | start <id> | stop <id> | status <id>'
                Write-Output 'stage connect <id> <seat|all> | disconnect <id> <seat> | rejoin <id> <seat>'
                Write-Output 'stage input <id> <seat> <x> <y> [action ...] | claim <id> <seat> <opportunity> <option>'
                Write-Output 'stage prepare <id> RoomBoundary HandoffBefore|HandoffAfter|HandoffGuestDown|HandoffPrimaryDown'
                Write-Output 'stage prepare <id> NightBoundary DepartureReady|Departed|Returned'
                Write-Output 'stage env <id> enemy <type> <count> <hp> | boon <seed> <GodUpgrade> | door <id>'
                Write-Output 'stage env <id> handoff [mapGeneration] | kill-all [mapGeneration]'
                Write-Output 'stage env <id> kill-player <seat> [mapGeneration]'
                Write-Output 'stage prepare <id> Campaign | stage env <id> campaign <requestId> <mapGeneration> <offeredToken>'
                Write-Output 'stage prepare <id> EndingCredits (restored House farewell, credits and return)'
                Write-Output 'stage prepare <id> HadesSpear -Prerequisite dialogue:ZagreusPastMeeting04_3'
                Write-Output 'stage prepare <id> Guardian Hecate|Scylla|Cerberus|Chronos|Polyphemus|Eris|Prometheus|Typhon'
                Write-Output 'stage env <id> guardian <requestId> <mapGeneration> <offeredToken>'
                Write-Output 'stage prepare <id> Hub_Main Cauldron [-Prerequisite <items>] | stage env <id> cauldron <requestId> <mapGeneration> <offeredToken>'
                Write-Output 'For HandoffPrimaryDown, connect a guest seat (2-4) after start. Use status to check handoffReady; the handoff places that survivor in range.'
                Write-Output 'After handoff, status shows before, current room and players, and revival readback for the downed variants.'
                Write-Output 'stage quest <id> status <quest> | cash-out <quest> | claim <seat> <quest>'
                Write-Output 'stage wallet <id> quote <seat> gift:dora-first | spend <seat> gift:dora-first <quoteId>'
                Write-Output 'stage garden <id> plant|harvest <plotId>'
                exit 0
            }
            Invoke-StageAction $Command[1..($Command.Count - 1)] -Prerequisite $Prerequisite | ConvertTo-Json -Depth 8
        } catch {
            Write-Error $_.Exception.Message
            exit 2
        }
        exit 0
    }
    if ($head -in 'input', 'play', 'enter', 'player' -and (Get-ReadOnlyMode (Get-ControlStatus))) {
        Write-Error "The current observer or play client is read-only."
        exit 2
    }
    if ($head -eq "help" -and $Command.Count -eq 1) {
        if (-not (Get-ReadOnlyMode (Get-ControlStatus))) { Add-ControlCommand "help" }
        Write-Output "input <seat> <moveX> <moveY> [action ...]"
        Write-Output "reward list <seat> | reward take <seat> <rewardId> | reward choose <seat> <option> (any god's boon or room reward; waits for the game's reply)"
        Write-Output "exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status (D039 exit vote; host seat via the control queue, a guest seat via its own client)"
        Write-Output "boon <seat> <room/reward/round> <option> (obsolete scoped form of reward choose; same backend)"
        Write-Output "env kill-all dispatches stock deaths to current hostiles on the local authority. Read the game receipt with status."
        Write-Output 'stage help lists the isolated stage commands.'
        Write-Output 'trace record <seconds> <out> [seat] | trace info <file> (test-only snapshot v2 recorder; authority needs allowWatch, docs/view-protocol.md)'
        Write-Output 'view synth <out> [options] | replay <trace> | stop | status | capture <label> | check <trace> | anim <k> <clip> [Key=Value ...] (test-only guest view, docs/guest-view.md)'
        Write-Output 'dual prepare [Setup.exe] [guestview] | start [guest] | status | enter <map> [timeout] | god <seat|all> on|off | ready normal|drop|delay <s> | stop | input <x> <y> [seconds] [Attack1|Attack2] | rtt [count] | mouse [passthrough on|off] (test-only two-instance probe, docs/dual-instance.md)'
        Write-Output 'trio run --owner <task> --expect <duration> [--wait s] --cmd "<command>" | status | attach | lock [extend --owner <task> --by <duration>] | parity | (inside run) start|recover|stop|reload|reset|enter|input|god|latency|mouse|bots|record (test-only resident server + two guests, docs/trio.md)'
        Write-Output 'bots start [--seats 1,2] [--seconds N] | status | stop (test-only duo bots on the dual package, docs/bots.md)'
        Write-Output 'campaign help lists the automated four-player campaign and reports.'
        Write-Output 'profile create <name> [<seat1> <seat2> <seat3> <seat4>] | import <new-name> <checkpoint.0|checkpoint.1> | open <name> | status <name> | stop <name>'
        Write-Output "player remove <slot|name> marks the seat offline. Use player add <same name> to reconnect."
        if (Get-ReadOnlyMode (Get-ControlStatus)) {
            Write-Output "Read-only client. Run h2t.ps1 status to view the latest snapshot."
        } else {
            Write-Output "queued help. Run h2t.ps1 status after the game polls to see the V1 action names."
        }
        exit 0
    }
    if ($head -eq "env" -and $action -eq "kill-all") {
        if ($Command.Count -ne 2) {
            Write-Error "usage: h2t.ps1 env kill-all"
            exit 2
        }
        if (-not (Test-PollingAuthority (Get-ControlStatus))) {
            Write-Error "env kill-all requires the local polling authority."
            exit 2
        }
        Add-ControlCommand "env kill-all"
        Write-Output "queued env kill-all"
        exit 0
    }
    if ($head -eq "boon") {
        if (-not (Test-PollingAuthority (Get-ControlStatus))) {
            Write-Error "Boon claims require the local polling authority."
            exit 2
        }
        $line = if ($Command.Count -eq 4) { Get-BoonCommand $Command[1] $Command[2] $Command[3] }
        if (-not $line) {
            Write-Error "usage: h2t.ps1 boon <seat> <room/reward/round> <option>"
            exit 2
        }
        Add-ControlCommand $line
        Write-Output "queued $line"
        exit 0
    }
    if ($head -ceq "reward") {
        if (-not (Wait-PollingAuthority)) {
            Write-Error "Reward commands require the local polling authority."
            exit 2
        }
        $line = Get-RewardCommand @($Command | Select-Object -Skip 1)
        if (-not $line) {
            Write-Error "usage: h2t.ps1 reward list <seat> | reward take <seat> <rewardId> | reward choose <seat> <option>"
            exit 2
        }
        $reply = Invoke-RewardCommand $line
        Write-Output $reply.text
        if (-not $reply.ok) { exit 1 }
        exit 0
    }
    if ($head -eq "input") {
        if ($Command.Count -lt 4 -or ($Command[1..($Command.Count - 1)] -match '^$|\s')) {
            Write-Error "usage: h2t.ps1 input <seat> <moveX> <moveY> [action ...]"
            exit 2
        }
        $line = "input " + ($Command[1..($Command.Count - 1)] -join " ")
        Add-ControlCommand $line
        Write-Output "queued $line"
        exit 0
    }
    if ($head -eq "play") {
        Initialize-Playback
        Add-ControlCommand "play"
        Write-Output "queued play"
        exit 0
    }
    if ($head -eq "enter") {
        if ($Command.Count -gt 2 -or ($Command.Count -eq 2 -and -not (Test-MapName $Command[1]))) {
            Write-Error "usage: h2t.ps1 enter [F_Test | F_Combat01]"
            exit 2
        }
        $map = "F_Test"
        if ($Command.Count -ge 2) { $map = $Command[1] }
        Add-ControlCommand "enter $map"
        Write-Output "queued enter $map"
        exit 0
    }
    if ($head -eq "status" -or $head -eq "players") {
        Write-Output (Get-ControlStatus)
        exit 0
    }
    if ($head -eq "player" -and $action -eq "add") {
        $line = "player add"
        if ($Command.Count -ge 3) {
            $line += " " + ($Command[2..($Command.Count - 1)] -join " ")
        }
        Add-ControlCommand $line
        Write-Output "queued $line"
        exit 0
    }
    if ($head -eq "player" -and $action -eq "remove") {
        if ($Command.Count -lt 3) {
            Write-Error "usage: h2t.ps1 player remove <slot|name>"
            exit 2
        }
        $line = "player remove " + ($Command[2..($Command.Count - 1)] -join " ")
        Add-ControlCommand $line
        Write-Output "queued $line"
        exit 0
    }
    Write-Error "usage: h2t.ps1 [help | input <seat> <moveX> <moveY> [action ...] | reward list|take|choose <seat> [id|option] | boon <seat> <room/reward/round> <option> | env kill-all | enter [map] | play | status | players | player add [name] | player remove <slot|name>]"
    exit 2
}

$webRoot = Join-Path $PSScriptRoot 'control-web'
$historyRoot = Join-Path $control 'history'
$historyFiles = @('run-output.txt', 'stages.txt', 'snapshots.tsv', 'door.log')
$assets = @{
    '/' = @('index.html', 'text/html')
    '/index.html' = @('index.html', 'text/html')
    '/control.css' = @('control.css', 'text/css')
    '/control.js' = @('control.js', 'text/javascript')
    '/stages.js' = @('stages.js', 'text/javascript')
    '/profile.js' = @('profile.js', 'text/javascript')
    '/dual.js' = @('dual.js', 'text/javascript')
    '/trio.js' = @('trio.js', 'text/javascript')
    '/trace.js' = @('trace.js', 'text/javascript')
    '/bots.js' = @('bots.js', 'text/javascript')
    '/view.js' = @('view.js', 'text/javascript')
    '/reward.js' = @('reward.js', 'text/javascript')
    '/exit.js' = @('exit.js', 'text/javascript')
    '/media.js' = @('media.js', 'text/javascript')
    '/stages.css' = @('stages.css', 'text/css')
}

function Write-Response($context, [int]$code, [string]$contentType, [string]$body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $response = $context.Response
    $response.StatusCode = $code
    $response.ContentType = "$contentType; charset=utf-8"
    $response.Headers['Cache-Control'] = 'no-store'
    $response.Headers['X-Content-Type-Options'] = 'nosniff'
    $response.Headers['Content-Security-Policy'] = "default-src 'self'; frame-ancestors 'none'; base-uri 'none'"
    $response.ContentLength64 = $bytes.Length
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
    $response.Close()
}

function Get-HistoryItem([string]$Path) {
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($item -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return $item
    }
}

function Get-HistoryRun([string]$Id) {
    if ($Id -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') { return }
    $root = Get-HistoryItem $historyRoot
    if ($root -and $root.PSIsContainer) {
        $run = Get-HistoryItem (Join-Path $root.FullName $Id)
        if ($run -and $run.PSIsContainer) { return $run }
    }
}

function Get-HistoryFiles($Run) {
    foreach ($name in $historyFiles) {
        $file = Get-HistoryItem (Join-Path $Run.FullName $name)
        if ($file -and -not $file.PSIsContainer) { $file }
    }
}

function Get-HistoryIndex {
    $root = Get-HistoryItem $historyRoot
    if (-not $root -or -not $root.PSIsContainer) { return }
    foreach ($dir in (Get-ChildItem -LiteralPath $root.FullName -Directory | Sort-Object Name -Descending)) {
        $run = Get-HistoryRun $dir.Name
        if (-not $run) { continue }
        $files = @(Get-HistoryFiles $run)
        if ($files.Count) {
            [ordered]@{ id = $run.Name; files = @($files | ForEach-Object Name) }
        }
    }
}

function Get-WebQuery($Url) {
    $query = @{}
    foreach ($pair in $Url.Query.TrimStart('?').Split('&')) {
        if (-not $pair) { continue }
        $parts = $pair.Split('=', 2)
        if ($parts.Length -ne 2) { return }
        $key = [Uri]::UnescapeDataString($parts[0])
        if ($query.ContainsKey($key)) { return }
        $query[$key] = [Uri]::UnescapeDataString($parts[1].Replace('+', ' '))
    }
    return $query
}

function Get-WebCommand($Request) {
    $query = Get-WebQuery $Request.Url
    if ($null -eq $query) { return }
    switch ($Request.Url.AbsolutePath) {
        '/api/env/kill-all' {
            if ($query.Count -eq 0 -and -not $Request.HasEntityBody) { return 'env kill-all' }
        }
        '/api/boon' {
            if ($query.Count -eq 3 -and $query.ContainsKey('seat') -and $query.ContainsKey('opportunity') -and
                $query.ContainsKey('option') -and -not $Request.HasEntityBody) {
                return (Get-BoonCommand $query['seat'] $query['opportunity'] $query['option'])
            }
        }
        '/api/enter' {
            $map = [string]$query['map']
            if (-not $map) { $map = 'F_Test' }
            if (Test-MapName $map) { return "enter $map" }
        }
        '/api/play' {
            return 'play'
        }
        '/api/player/add' {
            $name = ([string]$query['name']).Trim()
            if ($name -match '[\x00-\x1F\x7F]') { return }
            if ($name) { return "player add $name" }
            return 'player add'
        }
        '/api/player/remove' {
            $who = ([string]$query['who']).Trim()
            if ($who -and $who -notmatch '[\x00-\x1F\x7F]') { return "player remove $who" }
        }
        '/api/input' {
            $seat = [string]$query['seat']
            $x = [string]$query['x']
            $y = [string]$query['y']
            $buttons = ([string]$query['actions']).Trim()
            if ($seat -cnotmatch '\A[1-9][0-9]{0,15}\z' -or [long]$seat -gt 9007199254740991 -or
                $x -match '\s' -or $y -match '\s' -or
                -not (Test-InputAxis $x) -or -not (Test-InputAxis $y)) { return }
            if ($buttons -and $buttons -cnotmatch '\A(Attack1|Attack2)( (Attack1|Attack2))?\z') { return }
            return ("input $seat $x $y $buttons").TrimEnd()
        }
    }
}

# Test-only two-instance probe (tools/dual): GET /api/dual reads status,
# POST /api/dual/action?op=prepare|start|stop|latency&rtt=<ms>&jitter=<ms> runs the same backend as the CLI.
function Send-DualResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/dual/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid dual arguments.' }
        . "$PSScriptRoot/dual/dual.ps1"
        if ($method -ceq 'POST') {
            if ($query.op -ceq 'latency' -and $query.Count -eq 3 -and $query.rtt -cmatch '\A\d{1,4}(\.\d+)?\z' -and $query.jitter -cmatch '\A\d{1,4}(\.\d+)?\z') {
                $result = Invoke-DualAction @('latency', $query.rtt, $query.jitter)
            } elseif ($query.Count -ne 1 -or $query.op -cnotin @('prepare', 'start', 'stop')) {
                throw 'Use op=prepare, start, stop or latency&rtt=<ms>&jitter=<ms>.'
            } else {
                $result = Invoke-DualAction @($query.op)
            }
        } elseif ($query.Count -eq 0) {
            $result = Invoke-DualAction @('status')
        } else {
            throw 'Status takes no arguments.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 6 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

# Test-only resident trio (tools/trio, docs/trio.md, D052): GET /api/trio is the
# server panel readback (no lock); POST /api/trio/action?op=reset|enter|latency|mouse|reload
# runs the CLI backend under the trio lock held by this page for that one action (D051).
function Send-TrioResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/trio/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    $code = 200
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid trio arguments.' }
        . "$PSScriptRoot/trio/trio.ps1"
        if ($method -ceq 'POST') {
            $words = Get-TrioPageWords $query
            try { $result = Invoke-TrioPageAction $words }
            catch { if ($_.Exception.Message -like 'trio is held by*') { $code = 409 }; throw }
        } elseif ($query.Count -eq 0) {
            $result = Get-TrioPanel
        } else {
            throw 'Status takes no arguments.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-Response $Context ($(if ($code -ne 200) { $code } else { 400 })) 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

# Test-only duo bots (tools/bots, docs/bots.md): GET /api/bots is `bots status`,
# POST /api/bots/action?op=start[&seats=1,2][&seconds=N] | op=stop the same CLI backend.
function Send-BotsResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/bots/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid bots arguments.' }
        . "$PSScriptRoot/bots/bots.ps1"
        if ($method -ceq 'POST') {
            if ($query.op -ceq 'start') {
                $words = @('start')
                foreach ($key in $query.Keys) {
                    if ($key -ceq 'seats' -or $key -ceq 'seconds') { $words += @("--$key", [string]$query[$key]) }
                    elseif ($key -cne 'op') { throw "Unknown argument $key." }
                }
                $result = Invoke-BotsAction $words
            } elseif ($query.op -ceq 'stop' -and $query.Count -eq 1) {
                $result = Invoke-BotsAction @('stop')
            } else {
                throw 'Use op=start[&seats=1,2][&seconds=N] or op=stop.'
            }
        } elseif ($query.Count -eq 0) {
            $result = Invoke-BotsAction @('status')
        } else {
            throw 'Status takes no arguments.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

# Test-only trace recorder (tools/trace): GET /api/trace lists recent traces,
# POST /api/trace/action?op=record&seconds=N starts one, GET /api/trace?name=... prints its info.
function Send-TraceResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/trace/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid trace arguments.' }
        . "$PSScriptRoot/trace/trace.ps1"
        if ($method -ceq 'POST') {
            if ($query.op -cne 'record' -or -not $query.ContainsKey('seconds')) { throw 'Use op=record&seconds=N.' }
            $seat = if ($query.ContainsKey('seat')) { $query.seat } else { '2' }
            $result = Start-TraceRecord $query.seconds $seat
        } elseif ($query.Count -eq 0) {
            $result = Get-TraceList
        } elseif ($query.Count -eq 1 -and $query.ContainsKey('name')) {
            $result = Invoke-TraceWebInfo $query.name
        } else {
            throw 'Use no arguments or name=<trace>.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 6 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

# Test-only guest view (tools/trace): GET /api/view reads status,
# POST /api/view/action?op=replay&trace=<path> | op=capture&label=<label> runs the CLI backend.
function Send-ViewResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/view/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid view arguments.' }
        . "$PSScriptRoot/trace/view.ps1"
        if ($method -ceq 'POST') {
            if ($query.op -ceq 'replay' -and $query.Count -eq 2 -and $query.trace -and $query.trace -notmatch '[\x00-\x1F]') {
                $result = Invoke-ViewAction @('replay', $query.trace)
            } elseif ($query.op -ceq 'capture' -and $query.Count -eq 2 -and $query.label -cmatch '\A[A-Za-z0-9_-]{1,40}\z') {
                $result = Invoke-ViewAction @('capture', $query.label)
            } else { throw 'Use op=replay&trace=<path> or op=capture&label=<label>.' }
        } elseif ($query.Count -eq 0) {
            $result = Invoke-ViewAction @('status')
        } else {
            throw 'Status takes no arguments.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

# Test-only OBS recording (tools/media): GET /api/record reads status,
# POST /api/record/action?op=start&label=<label>&layout=dual|guest|authority | op=stop runs the CLI backend.
function Send-RecordResponse($Context, [string]$Address) {
    $request = $Context.Request
    $method = if ($request.Url.AbsolutePath -ceq '/api/record/action') { 'POST' } else { 'GET' }
    if ($request.HttpMethod -cne $method) {
        $Context.Response.Headers['Allow'] = $method
        Write-Response $Context 405 'text/plain' "ERR $method required"
        return
    }
    if (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $Address) -or
        $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
        Write-Response $Context 403 'text/plain' 'ERR local page required'
        return
    }
    try {
        $query = Get-WebQuery $request.Url
        if ($null -eq $query -or $request.HasEntityBody) { throw 'Invalid record arguments.' }
        . "$PSScriptRoot/media/record.ps1"
        if ($method -ceq 'POST') {
            if ($query.op -ceq 'start' -and $query.Count -eq 3 -and $query.label -cmatch '\A[A-Za-z0-9_-]{1,40}\z' -and
                $query.layout -cin 'dual', 'guest', 'authority') {
                $result = Invoke-RecordAction @('start', $query.label, '--layout', $query.layout)
            } elseif ($query.op -ceq 'stop' -and $query.Count -eq 1) {
                $result = Invoke-RecordAction @('stop')
            } else { throw 'Use op=start&label=<label>&layout=dual|guest|authority or op=stop.' }
        } elseif ($query.Count -eq 0) {
            $result = Invoke-RecordAction @('status')
        } else {
            throw 'Status takes no arguments.'
        }
        Write-Response $Context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
    } catch {
        Write-Response $Context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
    }
}

$listener = New-Object System.Net.HttpListener
$address = "http://127.0.0.1:$Port"
$listener.Prefixes.Add("$address/")
$listener.Start()
Write-Output "$address/"
try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $request = $context.Request
        $path = $request.Url.AbsolutePath
        try {
            if ($path -cin @('/api/stage', '/api/stage/action')) {
                Send-StageResponse $context $address
            } elseif ($path -cin @('/api/trace', '/api/trace/action')) {
                Send-TraceResponse $context $address
            } elseif ($path -cin @('/api/dual', '/api/dual/action')) {
                Send-DualResponse $context $address
            } elseif ($path -cin @('/api/trio', '/api/trio/action')) {
                Send-TrioResponse $context $address
            } elseif ($path -cin @('/api/bots', '/api/bots/action')) {
                Send-BotsResponse $context $address
            } elseif ($path -cin @('/api/view', '/api/view/action')) {
                Send-ViewResponse $context $address
            } elseif ($path -ceq '/api/exit') {
                # Exit vote panel (D039): POST /api/exit?op=start|confirm|cancel|status[&seat=<n>][&door=<id>]
                # runs the same backend as h2t.ps1 exit and returns its JSON.
                $query = Get-WebQuery $request.Url
                if ($request.HttpMethod -ne 'POST') {
                    $context.Response.Headers['Allow'] = 'POST'
                    Write-Response $context 405 'text/plain' "ERR POST required`n"
                } elseif (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $address) -or
                          $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
                    Write-Response $context 403 'text/plain' "ERR local page required`n"
                } else {
                    try {
                        if ($null -eq $query) { throw 'Invalid exit arguments.' }
                        $words = @([string]$query['op'])
                        if ($query['seat']) { $words += [string]$query['seat'] }
                        if ($query['door']) { $words += [string]$query['door'] }
                        . "$PSScriptRoot/exit/exit.ps1"
                        $result = Invoke-ExitAction $words $control
                        Write-Response $context 200 'application/json' ($result | ConvertTo-Json -Depth 8 -Compress)
                    } catch {
                        Write-Response $context 400 'application/json' (@{ error = $_.Exception.Message } | ConvertTo-Json -Compress)
                    }
                }
            } elseif ($path -ceq '/api/reward') {
                # Reward panel: POST /api/reward?op=list|take|choose&seat=<n>[&arg=<rewardId|option>]
                # runs the same game command as h2t.ps1 reward and returns its reply.
                $query = Get-WebQuery $request.Url
                $words = $null
                if ($query -and $query['op']) {
                    $words = @([string]$query['op'], [string]$query['seat'])
                    if ($query['arg']) { $words += [string]$query['arg'] }
                }
                $line = if ($words) { Get-RewardCommand $words }
                if ($request.HttpMethod -ne 'POST') {
                    $context.Response.Headers['Allow'] = 'POST'
                    Write-Response $context 405 'text/plain' "ERR POST required`n"
                } elseif (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $address) -or
                          $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
                    Write-Response $context 403 'text/plain' "ERR local page required`n"
                } elseif (-not (Wait-PollingAuthority)) {
                    Write-Response $context 409 'text/plain' "ERR local polling authority required`n"
                } elseif (-not $line) {
                    Write-Response $context 400 'text/plain' "ERR invalid command arguments`n"
                } else {
                    $reply = Invoke-RewardCommand $line
                    Write-Response $context 200 'text/plain' ($reply.text + "`n")
                }
            } elseif ($path -cin @('/api/record', '/api/record/action')) {
                Send-RecordResponse $context $address
            } elseif ($path -cin @('/api/profile', '/api/profile/action')) {
                Send-PrivateProfileResponse $context $address
            } elseif ($path -in '/api/player/add', '/api/player/remove', '/api/input', '/api/enter', '/api/play', '/api/boon', '/api/env/kill-all') {
                $snapshot = Get-ControlStatus
                if ($request.HttpMethod -ne 'POST') {
                    $context.Response.Headers['Allow'] = 'POST'
                    Write-Response $context 405 'text/plain' "ERR POST required`n"
                } elseif (($request.Headers['Origin'] -and $request.Headers['Origin'] -cne $address) -or
                          $request.Headers['Sec-Fetch-Site'] -eq 'cross-site') {
                    Write-Response $context 403 'text/plain' "ERR local page required`n"
                } elseif (Get-ReadOnlyMode $snapshot) {
                    Write-Response $context 409 'text/plain' "ERR observer or play client is read-only`n"
                } elseif ($path -in '/api/boon', '/api/env/kill-all' -and -not (Test-PollingAuthority $snapshot)) {
                    Write-Response $context 409 'text/plain' "ERR local polling authority required`n"
                } else {
                    $line = Get-WebCommand $request
                    if ($line) {
                        if ($line -eq 'play') { Initialize-Playback }
                        Add-ControlCommand $line
                        Write-Response $context 200 'text/plain' "queued $line`n"
                    } else {
                        Write-Response $context 400 'text/plain' "ERR invalid command arguments`n"
                    }
                }
            } elseif ($request.HttpMethod -ne 'GET') {
                $context.Response.Headers['Allow'] = 'GET'
                Write-Response $context 405 'text/plain' "ERR GET required`n"
            } elseif ($assets.ContainsKey($path)) {
                $asset, $type = $assets[$path]
                Write-Response $context 200 $type ([IO.File]::ReadAllText((Join-Path $webRoot $asset)))
            } elseif ($path -eq '/api/status') {
                Write-Response $context 200 'text/plain' ((Get-ControlStatus) + "`n")
            } elseif ($path -eq '/api/live') {
                $status = Get-ControlStatus
                $file = Get-Item -LiteralPath $statusPath -ErrorAction SilentlyContinue
                $updated = $null
                if ($file) { $updated = $file.LastWriteTimeUtc.ToString('o') }
                $body = @{ status = $status; updatedAt = $updated } | ConvertTo-Json -Compress
                Write-Response $context 200 'application/json' $body
            } elseif ($path -eq '/api/history') {
                Write-Response $context 200 'application/json' (ConvertTo-Json -InputObject @(Get-HistoryIndex) -Depth 4 -Compress)
            } elseif ($path -eq '/api/history/file') {
                $query = Get-WebQuery $request.Url
                $run = if ($query) { Get-HistoryRun $query['run'] }
                $name = if ($query) { [string]$query['file'] }
                $file = if ($run -and $name -cin $historyFiles) {
                    Get-HistoryItem (Join-Path $run.FullName $name)
                }
                if ($file -and -not $file.PSIsContainer) {
                    Write-Response $context 200 'text/plain' ([IO.File]::ReadAllText($file.FullName))
                } else {
                    Write-Response $context 404 'text/plain' "ERR record not found`n"
                }
            } else {
                Write-Response $context 404 'text/plain' "ERR not found`n"
            }
        } catch {
            try { Write-Response $context 500 'text/plain' "ERR internal`n" } catch { $context.Response.Abort() }
        }
    }
} finally {
    $listener.Close()
}
