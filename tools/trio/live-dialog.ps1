# Test-only live readback of dialogue as state (D056) and the choice vote
# (D057) on trio (docs/dialogue.md). Takes the lock with a multi-step hold
# (trio reload --owner, held by this script's process); every phase is one
# pre-state (CLI only) + one action + polled readbacks, recorded (D042):
#   talk     reset new F_Story01; npc spawn NPC_Nemesis_01 next to seat 2;
#            npc queue NemesisFirstMeeting (no choices) -> action: seat 2 uses
#            the NPC. Readback: server dialogue started by seat 2, the record
#            written once (TextLinesRecord, NPCInteractions = 1), both guest
#            windows draw line 1; seat 1's advance refused, seat 2's moves to
#            line 2; seat 1's input during the dialogue leaves its hero still
#            (hud.blk, ownSeat pausedBy=blocked); the last advance ends it.
#   tie / same / abstain / none
#            pre-state: the Nemesis choice line NemesisBecomingCloserGetFreeItem01
#            (state set its stock prerequisite, spawn, queue, use, seat 2
#            advances to the choice line). Action: the votes (different /
#            same / seat 2 silent until the deadline / nobody until the
#            deadline, then seat 1 refused and seat 2 decides). Readback: the
#            D057 result and reason, TextLinesChoiceRecord written, the branch
#            line, the branch's reward drop exactly once.
# Every phase also reads back both guests' presentation: talkView drawn with
# the same line, puppets > 0, viewGuard errors delta 0, gate PlayTextLines=0.
#   powershell -File tools\trio\live-dialog.ps1 -Out <dir> [-Owner dialog] [-Publish]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Owner = 'dialog', [string]$Expect = '45m', [int]$Wait = 3600,
    [string]$Label = 'dialog', [string]$Phases = 'talk,tie,same,abstain,none', [switch]$Publish)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$h2t = "$Repo\tools\h2t.ps1"
$null = New-Item -ItemType Directory -Path $Out -Force
$log = "$Out\live.md"
$utf8 = New-Object Text.UTF8Encoding $false
[IO.File]::WriteAllText($log, "# $Label $(Get-Date -Format s) commit $((& git -C $Repo rev-parse --short HEAD))`n", $utf8)
function Note([string]$Text) { [IO.File]::AppendAllText($log, "$Text`n", $utf8); Write-Host $Text }
$script:failures = @()
$script:rows = @()
function Fail([string]$Why) { Note "**FAIL** $Why"; $script:failures += $Why }
function Check([string]$Phase, [string]$What, $Ok, [string]$Value) {
    $script:rows += [ordered]@{ phase = $Phase; check = $What; ok = [bool]$Ok; value = $Value }
    if ($Ok) { Note "- ok $What ($Value)" } else { Fail "$Phase`: $What ($Value)" }
}
# A child process: the lock taken by trio reload --owner is held by this script.
function Trio([string[]]$Words, [switch]$MayFail) {
    $ErrorActionPreference = 'Continue'
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $h2t trio @Words 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $shown = if ($text.Length -gt 3000) { $text.Substring(0, 3000) + ' ...' } else { $text }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($shown.Trim())`n``````")
    if ($code -and !$MayFail) { throw "trio $($Words -join ' ') failed: $shown" }
    if ($MayFail) { return [ordered]@{ code = $code; text = $text } }
    try { return $text | ConvertFrom-Json } catch { return $text }
}
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$guests = @('guest1', 'guest2')
function ReadShared([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return '' }
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            try { return (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
        } catch { Start-Sleep -Milliseconds 50 }
    }
    return ''
}
function Num([string]$Text, [string]$Name) {
    if ($Text -and $Text -cmatch "(?:\A| )$Name=(-?[0-9.]+)") { return [double]$Matches[1] }
    return $null
}
function Field([string]$Text, [string]$Name) {
    if ($Text -and $Text -cmatch "(?:\A| )$Name=(\S*)") { return $Matches[1] }
    return $null
}
function Sample([string]$Guest) {
    $text = ReadShared "$package\$Guest\profile\Hades2Together\view-status.txt"
    $lines = @($text -split "`r?`n")
    function Line([string]$Prefix) { return @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0] }
    return [ordered]@{
        guest = $Guest; talk = Line 'talkView '; parts = @($lines | Where-Object { $_.StartsWith('talkViewPart ') })
        sent = Line 'talkSent '; own = Line 'ownSeat '; puppets = Num (Line 'puppets count=') 'count'
        errors = Num (Line 'viewGuard ') 'errors'; gate = Line 'gateRejected '
    }
}
function ShowGuest($S) {
    Note "- $($S.guest): ``$($S.talk)``"
    foreach ($p in $S.parts) { Note "  - ``$p``" }
    Note "  - ``$($S.sent)``"
    $own = if ($S.own -and $S.own.Length -gt 300) { $S.own.Substring(0, 300) } else { $S.own }
    Note "  - ``$own``"
    Note "  - puppets=$($S.puppets) viewGuard.errors=$($S.errors) ``$($S.gate)``"
}
# status.txt is rewritten every step: a read can catch it mid-write (empty); retry for up to 2 s.
function ServerTalk() {
    $deadline = [DateTime]::UtcNow.AddSeconds(2)
    do {
        $text = ReadShared "$package\server\profile\Hades2Together\status.txt"
        $lines = @($text -split "`r?`n" | Where-Object { $_ -cmatch '\Atalk' })
        if (@($lines | Where-Object { $_ -cmatch '\AtalkStock ' }).Count) { return $lines }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return $lines
}
function TalkLine([string]$Prefix) { return @(ServerTalk | Where-Object { $_.StartsWith("$Prefix ", [StringComparison]::Ordinal) })[0] }
function StateGet([string]$Path) {
    $r = Trio @('state', 'get', $Path)
    $v = $r.values.$Path
    if ($null -ne $v) { return [string]$v }
    return ($r | ConvertTo-Json -Compress -Depth 6)
}
# Both guests draw line n of the dialogue: the guest-side readback (testing.md rule 9).
function GuestsShow([string]$Phase, [int]$N, $Before) {
    $null = Trio @('wait', 'talkview', '1', "$N", '--timeout', '10')
    $null = Trio @('wait', 'talkview', '2', "$N", '--timeout', '10')
    $all = @($guests | ForEach-Object { Sample $_ })
    foreach ($s in $all) { ShowGuest $s }
    $key = Field $all[0].talk 'key'
    for ($i = 0; $i -lt $guests.Count; $i++) {
        $s = $all[$i]
        Check $Phase "$($s.guest) draws line $N" ((Field $s.talk 'shown') -ceq 'true' -and (Field $s.talk 'n') -ceq "$N") (Field $s.talk 'key')
        Check $Phase "$($s.guest) same text key as guest1" ((Field $s.talk 'key') -ceq $key) "$(Field $s.talk 'key')"
        Check $Phase "$($s.guest) components exist" (@($s.parts | Where-Object { $_ -cmatch 'exists=false' }).Count -eq 0 -and $s.parts.Count -gt 0) "$($s.parts.Count) parts"
        Check $Phase "$($s.guest) puppets > 0" ($s.puppets -gt 0) "$($s.puppets)"
        Check $Phase "$($s.guest) viewGuard errors delta 0" ($null -ne $s.errors -and $s.errors -eq $Before[$i].errors) "$($Before[$i].errors) -> $($s.errors)"
        Check $Phase "$($s.guest) gate PlayTextLines=0" ((Field $s.gate 'PlayTextLines') -ceq '0' -and (Field $s.gate 'PlayTextLine') -ceq '0') "$(Field $s.gate 'PlayTextLines')/$(Field $s.gate 'PlayTextLine')"
    }
    return $all
}
function Pickups() {
    $r = Trio @('npc', 'list')
    $row = @($r.rows | Where-Object { $_ -is [string] -and $_.StartsWith('pickups ') })[0]
    return [ordered]@{ count = [int](Num $r.header 'pickups'); drops = [int](Num $r.header 'drops'); uses = [int](Num $r.header 'dropUses')
        row = "$row drops=$(Num $r.header 'drops') last=$(Field $r.header 'dropLast') uses=$(Num $r.header 'dropUses') useLast=$(Field $r.header 'dropUseLast')" }
}
function SetVote([double]$Seconds) {
    $null = Trio @('config', 'set', 'exitVoteSeconds', "$Seconds", '--owner', $Owner, '--expect', $Expect)
}
$videos = @()
# D042: every phase is recorded. A recorder failure (shared OBS) does not hide
# the phase's readbacks: it is a failed check of its own and the phase goes on.
function StartRecord([string]$Phase) {
    $r = Trio @('record', 'start', "$Label-$Phase") -MayFail
    if ($r.code) { Check $Phase 'recording started (D042)' $false (($r.text -replace '\s+', ' ').Substring(0, [Math]::Min(160, $r.text.Length))); return }
    $script:recording = $Phase
}
function StopRecord() {
    if (!$script:recording) { return }
    $phase = $script:recording; $script:recording = $null
    $r = Trio @('record', 'stop') -MayFail
    $file = $null
    try { $file = ($r.text | ConvertFrom-Json).file } catch { }
    $script:videos += [ordered]@{ phase = $phase; file = $file }
}

$Choice = 'NemesisBecomingCloserGetFreeItem01'
function PrepareChoice([string]$Phase) {
    $null = Trio @('reset', 'new', 'F_Story01')
    $null = Trio @('state', 'set', 'GameState.TextLinesChoiceRecord.NemesisPostCombatBecomingCloser01=Choice_NemesisAccept')
    # The choice line is in the stock NemesisRandomEvent variant (EncounterData_Story.lua:1972).
    $null = Trio @('npc', 'spawn', 'NPC_Nemesis_01', '2', 'NemesisRandomEvent')
    $null = Trio @('npc', 'queue', 'NPC_Nemesis_01', $Choice)
    $before = @($guests | ForEach-Object { Sample $_ })
    $pick0 = Pickups
    $delivered = if ((Field (TalkLine 'talk') 'counts') -cmatch 'deliveredChoice:(\d+)') { [int]$Matches[1] } else { 0 }
    $null = Trio @('talk', '2', 'use', 'NPC_Nemesis_01')
    $null = Trio @('wait', 'talk=advance', '--timeout', '15')
    $null = Trio @('talk', '2', 'advance')
    $null = Trio @('wait', 'talk=choice', '--timeout', '15')
    $null = GuestsShow $Phase 2 $before
    $all = @($guests | ForEach-Object { Sample $_ })
    foreach ($s in $all) { Check $Phase "$($s.guest) shows both choices" ((Field $s.talk 'choices') -ceq 'Choice_NemesisDecline|Choice_NemesisAccept') (Field $s.talk 'choices') }
    return [ordered]@{ before = $before; pickups = $pick0; delivered = $delivered }
}
# After the decision: the result, the record, the branch line and its drop (once).
function FinishChoice([string]$Phase, $Prep, [int]$Expected, [string]$Reason) {
    $null = Trio @('wait', 'talk=decided', '--timeout', '30')
    # The choice line ends when the stock shows the chosen branch (line 3): read its result then.
    $null = Trio @('wait', 'talkline=3', '--timeout', '15')
    $last = TalkLine 'talkLastLine'
    Note "server ``$last``"
    Check $Phase "vote result option $Expected" ((Field $last 'result') -ceq "$Expected") "$(Field $last 'result')"
    Check $Phase "vote reason $Reason" ((Field $last 'reason') -ceq $Reason) "$(Field $last 'reason')"
    $record = StateGet "GameState.TextLinesChoiceRecord.$Choice"
    $want = @('Choice_NemesisDecline', 'Choice_NemesisAccept')[$Expected - 1]
    Check $Phase "TextLinesChoiceRecord.$Choice" ($record -cmatch $want) $record
    # The counters are per server session (they add up over the phases): one more than before this phase.
    $counts = TalkLine 'talk'
    $after = if ((Field $counts 'counts') -cmatch 'deliveredChoice:(\d+)') { [int]$Matches[1] } else { 0 }
    Check $Phase 'choice delivered once' ($after -eq $Prep.delivered + 1) "deliveredChoice $($Prep.delivered) -> $after"
    # The branch line (Melinoe) waits for its initiator; then the dialogue ends.
    $null = GuestsShow $Phase 3 $Prep.before
    $null = Trio @('talk', '2', 'advance')
    $null = Trio @('wait', 'talk=idle', '--timeout', '20')
    if ($Expected -eq 1) {
        # Decline: NPCRewardDrop (PostLineThreadedFunctionName) drops one consumable.
        $deadline = [DateTime]::UtcNow.AddSeconds(8)
        do { $p = Pickups; if ($p.count -gt $Prep.pickups.count -or $p.uses -gt $Prep.pickups.uses) { break }; Start-Sleep -Milliseconds 500 } while ([DateTime]::UtcNow -lt $deadline)
        Start-Sleep -Seconds 2 # a second drop would come within the stock Interval (0.5 s)
        $p = Pickups
        Check $Phase 'branch reward function ran once (NPCRewardDrop)' ($p.drops -eq $Prep.pickups.drops + 1) "$($Prep.pickups.drops) -> $($p.drops) $($p.row)"
        # The one drop is either still on the floor or was used once (a heal drop auto-activates on the hero).
        $onFloor = $p.count - $Prep.pickups.count; $used = $p.uses - $Prep.pickups.uses
        Check $Phase 'branch reward took effect once (on the floor or used)' ($onFloor + $used -eq 1) "floor +$onFloor used +$used $($p.row)"
        if ($onFloor + $used -ne 1) { $null = Trio @('talk', 'status') }
    }
    Check $Phase 'choice record unchanged after the end' ((StateGet "GameState.TextLinesChoiceRecord.$Choice") -cmatch $want) 'once'
}

$script:recording = $null
$config0 = $null
$null = Trio @('reload', '--owner', $Owner, '--expect', $Expect, '--wait', "$Wait")
try {
    $config0 = Trio @('config')
    $phaseList = $Phases -split ','

    if ($phaseList -contains 'talk') {
        $phase = 'talk'
        Note "`n## talk: a line without choices, initiator seat 2"
        $null = Trio @('reset', 'new', 'F_Story01')
        $null = Trio @('npc', 'spawn', 'NPC_Nemesis_01', '2')
        $null = Trio @('npc', 'queue', 'NPC_Nemesis_01', 'NemesisFirstMeeting')
        $null = Trio @('npc', 'list')
        $before = @($guests | ForEach-Object { Sample $_ })
        StartRecord $phase
        $use = Trio @('talk', '2', 'use', 'NPC_Nemesis_01')
        $null = Trio @('wait', 'talk=advance', '--timeout', '15')
        $cur = TalkLine 'talkCurrent'
        Note "server ``$cur``"
        Check $phase 'initiator is seat 2' ((Field $cur 'initiator') -ceq '2') (Field $cur 'initiator')
        Check $phase 'textLines NemesisFirstMeeting' ((Field $cur 'name') -ceq 'NemesisFirstMeeting') (Field $cur 'name')
        Check $phase 'stock PlayingTextLines' ((Field (TalkLine 'talkStock') 'playing') -ceq 'true') (TalkLine 'talkStock')
        Check $phase 'TextLinesRecord written' ((StateGet 'GameState.TextLinesRecord.NemesisFirstMeeting') -cmatch 'true') 'true'
        Check $phase 'stock NPCInteractions once' ((StateGet 'GameState.NPCInteractions.NPC_Nemesis_01') -ceq '1') (StateGet 'GameState.NPCInteractions.NPC_Nemesis_01')
        $null = GuestsShow $phase 1 $before
        # Seat 1's input during the dialogue: its hero stays (hud.blk).
        $g1 = Sample 'guest1'
        $null = Trio @('input', '1', '1', '0', '1.0')
        $null = Trio @('wait', 'idle', '1', '--timeout', '20')
        $g1b = Sample 'guest1'
        Note "guest1 before ``$((Field $g1.own 'authority'))`` after ``$((Field $g1b.own 'authority'))`` pausedBy=$(Field $g1b.own 'pausedBy') blocked=$(Field $g1b.own 'blocked')"
        Check $phase 'seat 1 paused by the dialogue (hud.blk)' ((Field $g1b.own 'pausedBy') -ceq 'blocked') (Field $g1b.own 'pausedBy')
        Check $phase 'seat 1 authority position unchanged' ((Field $g1.own 'authority') -ceq (Field $g1b.own 'authority')) "$(Field $g1.own 'authority') -> $(Field $g1b.own 'authority')"
        Check $phase 'server neutral inputs counted' ((Num (TalkLine 'talkStock') 'blockedInputs') -gt 0) (TalkLine 'talkStock')
        # Seat 1 advance refused; seat 2 advance moves on.
        $r1 = Trio @('talk', '1', 'advance') -MayFail
        Check $phase 'seat 1 advance refused' ($r1.code -ne 0 -and $r1.text -cmatch 'only.the.initiator') ($r1.text -replace '\s+', ' ').Substring(0, [Math]::Min(200, $r1.text.Length))
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talkline=2', '--timeout', '15')
        $null = GuestsShow $phase 2 $before
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talk=idle', '--timeout', '20')
        $last = TalkLine 'talkLast'
        Note "server ``$last``"
        Check $phase 'dialogue over after 2 lines, started by seat 2' ((Field $last 'lines') -ceq '2' -and (Field $last 'initiator') -ceq '2') $last
        Check $phase 'NPCInteractions still 1' ((StateGet 'GameState.NPCInteractions.NPC_Nemesis_01') -ceq '1') 'once'
        $g1c = Sample 'guest1'
        Check $phase 'seat 1 no longer blocked' ((Field $g1c.own 'pausedBy') -cne 'blocked') (Field $g1c.own 'pausedBy')
        StopRecord
    }
    if ($phaseList -contains 'tie' -or $phaseList -contains 'same') { SetVote 20 }
    if ($phaseList -contains 'tie') {
        $phase = 'tie'
        Note "`n## tie: seat 1 votes 2 (Accept), seat 2 (initiator) votes 1 (Decline)"
        StartRecord $phase
        $prep = PrepareChoice $phase
        $null = Trio @('talk', '1', 'vote', '2')
        $null = Trio @('talk', '2', 'vote', '1')
        FinishChoice $phase $prep 1 'tie_initiator'
        StopRecord
    }
    if ($phaseList -contains 'same') {
        $phase = 'same'
        Note "`n## same: both vote 1 (Decline)"
        StartRecord $phase
        $prep = PrepareChoice $phase
        $null = Trio @('talk', '1', 'vote', '1')
        $null = Trio @('talk', '2', 'vote', '1')
        FinishChoice $phase $prep 1 'majority'
        StopRecord
    }
    if ($phaseList -contains 'abstain') {
        $phase = 'abstain'
        Note "`n## abstain: seat 1 votes 1, seat 2 silent until the deadline (8 s)"
        SetVote 8
        StartRecord $phase
        $prep = PrepareChoice $phase
        $null = Trio @('talk', '1', 'vote', '1')
        FinishChoice $phase $prep 1 'deadline_majority'
        StopRecord
    }
    if ($phaseList -contains 'none') {
        $phase = 'none'
        Note "`n## none: nobody votes by the deadline (1 s); seat 1 refused, seat 2 (initiator) decides"
        SetVote 1
        StartRecord $phase
        $prep = PrepareChoice $phase
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        do { $line = TalkLine 'talkLine'; if ((Field $line 'waitInitiator') -ceq 'true') { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $deadline)
        Note "server ``$line``"
        Check $phase 'deadline passed with no vote: initiator decides' ((Field $line 'waitInitiator') -ceq 'true') (Field $line 'waitInitiator')
        $r1 = Trio @('talk', '1', 'vote', '2') -MayFail
        Check $phase 'seat 1 vote refused after the deadline' ($r1.code -ne 0 -and $r1.text -cmatch 'seat.2.decides') ($r1.text -replace '\s+', ' ').Substring(0, [Math]::Min(200, $r1.text.Length))
        $null = Trio @('talk', '2', 'vote', '1')
        FinishChoice $phase $prep 1 'initiator'
        StopRecord
    }
} catch {
    Fail "aborted: $_"
} finally {
    StopRecord
    if ($config0 -and $config0.exitVoteSeconds -and $config0.exitVoteSeconds.override) {
        try { SetVote ([double]$config0.exitVoteSeconds.override) } catch { Note "config restore failed: $_" }
    } elseif ($config0) {
        try { SetVote 1 } catch { Note "config restore failed: $_" }
    }
    try { $null = Trio @('reset', 'safe') } catch { Note "final reset failed: $_" }
    try { $null = Trio @('release', '--owner', $Owner) } catch { Note "release failed: $_" }
    $json = $script:rows | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText("$Out\readbacks.json", $(if ($json) { $json } else { '[]' }), $utf8)
    [IO.File]::WriteAllText("$Out\videos.json", ($script:videos | ConvertTo-Json -Depth 3), $utf8)
    if ($Publish) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        foreach ($v in $script:videos) {
            if (!$v.file -or !(Test-Path -LiteralPath $v.file)) { Note "no video for $($v.phase)"; continue }
            $phaseRows = @($script:rows | Where-Object { $_.phase -ceq $v.phase })
            $rb = "$Out\readbacks-$($v.phase).json"
            [IO.File]::WriteAllText($rb, $(if ($phaseRows.Count) { ConvertTo-Json @($phaseRows) -Depth 4 } else { '[]' }), $utf8)
            $bad = @($phaseRows | Where-Object { !$_.ok }).Count
            # Titles and descriptions on the page are in Chinese (user, 2026-12-02; publish.py checks).
            $zh = @{ talk = '无选项对白：席 2 发起，只有发起者能推进'; tie = '选项投票平票：取发起者（席 2）的票'; same = '选项投票同票：多数决'
                abstain = '选项投票一席不投：到点按已投的票'; none = '选项投票到点无人投：只等发起者决定' }
            $status = if ($bad) { "失败 $bad/$($phaseRows.Count) 项" } else { "通过 $($phaseRows.Count) 项" }
            & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $v.file `
                --title "对话 $($v.phase)：$($zh[$v.phase])，$status" --desc "D056/D057 对话作为状态与选项投票，trio 实机，阶段 $($v.phase)（tools/trio/live-dialog.ps1）。前态全用 CLI 写入（reset new F_Story01、npc spawn/queue），一个动作，读回服务器与两个访客窗口。" `
                --task dialog --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
        }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall dialog checks passed"
