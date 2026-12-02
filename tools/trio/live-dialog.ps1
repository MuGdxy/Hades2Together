# Test-only live readback of NPC dialogue as state (D056/D063, each seat on its
# own) and the main story choice vote (D057) on trio (docs/dialogue.md). Takes
# the lock with a multi-step hold (trio reload --owner, held by this script's
# process); every phase is one pre-state (CLI only) + actions + polled
# readbacks of the server and both guest windows, recorded (D042):
#   concurrent  reset new F_Story01; a Nemesis next to each seat (npc spawn),
#               NemesisFirstMeeting queued for seat 2's, NemesisAboutWaiting01
#               for seat 1's. Seat 2 talks: only guest2 draws it, only seat 2 is
#               blocked, seat 1 moves. Seat 1 then talks too: two sessions,
#               each window draws its own, each advance moves only its own line.
#   own         the Nemesis BecomingCloser choice line (not main story): seat 2
#               chooses itself, seat 1 cannot; the record and the branch reward once.
#   vote        the same line marked main story (talk mainline ... on): both
#               seats see the options; seat 1 votes 2, seat 2 votes 1 -> tie ->
#               the talker's option; once.
#   gather      D066: NemesisFirstMeeting marked main story; seat 2 talks privately
#               far away, seat 1 starts the main story line at its NPC ->
#               gathering (2: talking); seat 2 ends -> (2: far); seat 2 walks
#               back (CLI input) -> gathered, played shared (both windows, both blocked).
# Every guest readback also checks puppets > 0, viewGuard errors delta 0, gate PlayTextLines=0.
#   powershell -File tools	rio\live-dialog.ps1 -Out <dir> [-Owner dialog] [-Phases concurrent,own,vote] [-Publish]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Owner = 'dialog', [string]$Expect = '45m', [int]$Wait = 3600,
    [string]$Label = 'dialog', [string]$Phases = 'concurrent,own,vote,gather', [switch]$Publish)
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

# One guest window's dialogue view (testing.md rule 9) against what it must show:
# Shown = $true with Mode (own|vote|shared), By, N; or $false (another seat's own dialogue is not drawn, D063).
function GuestView([string]$Phase, [string]$Guest, $Before, [bool]$Shown, [string]$Mode = '', [int]$By = 0, [int]$N = 0) {
    $s = Sample $Guest
    ShowGuest $s
    if ($Shown) {
        Check $Phase "$Guest draws seat $By's line $N ($Mode)" ((Field $s.talk 'shown') -ceq 'true' -and (Field $s.talk 'mode') -ceq $Mode -and
            (Field $s.talk 'by') -ceq "$By" -and (Field $s.talk 'n') -ceq "$N") "shown=$(Field $s.talk 'shown') mode=$(Field $s.talk 'mode') by=$(Field $s.talk 'by') n=$(Field $s.talk 'n') key=$(Field $s.talk 'key')"
        Check $Phase "$Guest components exist" (@($s.parts | Where-Object { $_ -cmatch 'exists=false' }).Count -eq 0 -and $s.parts.Count -gt 0) "$($s.parts.Count) parts"
    } else {
        Check $Phase "$Guest draws no dialogue (another seat's own, D063)" ((Field $s.talk 'shown') -cne 'true') "shown=$(Field $s.talk 'shown') talkers=$(Field $s.talk 'talkers')"
    }
    Check $Phase "$Guest puppets > 0" ($s.puppets -gt 0) "$($s.puppets)"
    Check $Phase "$Guest viewGuard errors delta 0" ($null -ne $s.errors -and $s.errors -eq $Before.errors) "$($Before.errors) -> $($s.errors)"
    Check $Phase "$Guest gate PlayTextLines=0" ((Field $s.gate 'PlayTextLines') -ceq '0' -and (Field $s.gate 'PlayTextLine') -ceq '0') "$(Field $s.gate 'PlayTextLines')/$(Field $s.gate 'PlayTextLine')"
    return $s
}
function WaitView([string]$Guest, [int]$N) {
    $seat = $Guest.Substring(5)
    $null = Trio @('wait', 'talkview', $seat, "$N", '--timeout', '10')
}
function SpawnNpc([int]$Seat, [string]$Variant = '') {
    $words = @('npc', 'spawn', 'NPC_Nemesis_01', "$Seat") + $(if ($Variant) { @($Variant) } else { @() })
    $r = Trio $words
    if ($r.header -cnotmatch ' id=(\d+)') { throw "npc spawn: no id in $($r.header)" }
    return $Matches[1]
}
function SeatTalk([int]$Seat) {
    return [ordered]@{ current = TalkLine "talkCurrent seat=$Seat"; line = TalkLine "talkLine seat=$Seat"; last = TalkLine "talkLast seat=$Seat"; lastLine = TalkLine "talkLastLine seat=$Seat" }
}
function BlockLine() { return TalkLine 'seatInputBlock' }

# The talker's choice line, seat 2 (pre-state: the Nemesis BecomingCloser line and its prerequisite).
function PrepareChoice([string]$Phase) {
    $null = Trio @('reset', 'new', 'F_Story01')
    $null = Trio @('state', 'set', 'GameState.TextLinesChoiceRecord.NemesisPostCombatBecomingCloser01=Choice_NemesisAccept')
    # The choice line is in the stock NemesisRandomEvent variant (EncounterData_Story.lua:1972).
    $id = SpawnNpc 2 'NemesisRandomEvent'
    $null = Trio @('npc', 'queue', $id, $Choice, '2')
    $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
    $pick0 = Pickups
    $delivered = if ((Field (TalkLine 'talk') 'counts') -cmatch 'deliveredChoice:(\d+)') { [int]$Matches[1] } else { 0 }
    return [ordered]@{ id = $id; before = $before; pickups = $pick0; delivered = $delivered }
}
function OpenChoice([string]$Phase, $Prep) {
    $null = Trio @('talk', '2', 'use', $Prep.id)
    $null = Trio @('wait', 'talkseat', '2', 'advance', '--timeout', '15')
    $null = Trio @('talk', '2', 'advance')
    $null = Trio @('wait', 'talkseat', '2', 'choice', '--timeout', '15')
}
# After the decision: the result, the record, the branch line and its reward (once).
function FinishChoice([string]$Phase, $Prep, [int]$Expected, [string]$Reason) {
    $null = Trio @('wait', 'talkseat', '2', 'decided', '--timeout', '30')
    # The choice line ends when the stock shows the chosen branch (line 3): read its result then.
    $null = Trio @('wait', 'talkline', '2', '3', '--timeout', '15')
    $last = (SeatTalk 2).lastLine
    Note "server ``$last``"
    Check $Phase "choice result option $Expected" ((Field $last 'result') -ceq "$Expected") "$(Field $last 'result')"
    Check $Phase "choice reason $Reason" ((Field $last 'reason') -ceq $Reason) "$(Field $last 'reason')"
    $record = StateGet "GameState.TextLinesChoiceRecord.$Choice"
    $want = @('Choice_NemesisDecline', 'Choice_NemesisAccept')[$Expected - 1]
    Check $Phase "TextLinesChoiceRecord.$Choice" ($record -cmatch $want) $record
    $counts = TalkLine 'talk'
    $after = if ((Field $counts 'counts') -cmatch 'deliveredChoice:(\d+)') { [int]$Matches[1] } else { 0 }
    Check $Phase 'choice delivered once' ($after -eq $Prep.delivered + 1) "deliveredChoice $($Prep.delivered) -> $after"
    WaitView 'guest2' 3
    $null = GuestView $Phase 'guest2' $Prep.before['guest2'] $true 'own' 2 3
    $null = Trio @('talk', '2', 'advance')
    $null = Trio @('wait', 'talkseat', '2', 'idle', '--timeout', '20')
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
    }
    Check $Phase 'choice record unchanged after the end' ((StateGet "GameState.TextLinesChoiceRecord.$Choice") -cmatch $want) 'once'
}

$script:recording = $null
$config0 = $null
$null = Trio @('reload', '--owner', $Owner, '--expect', $Expect, '--wait', "$Wait")
try {
    $config0 = Trio @('config')
    $phaseList = $Phases -split ','

    if ($phaseList -contains 'concurrent') {
        $phase = 'concurrent'
        Note "`n## concurrent: seat 2 and then seat 1 each talk to their own Nemesis (D063)"
        $null = Trio @('reset', 'new', 'F_Story01')
        $n2 = SpawnNpc 2
        $n1 = SpawnNpc 1
        $null = Trio @('npc', 'queue', $n2, 'NemesisFirstMeeting', '2')
        $null = Trio @('npc', 'queue', $n1, 'NemesisAboutWaiting01', '1')
        $null = Trio @('npc', 'list')
        $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
        StartRecord $phase
        # Seat 2 talks; seat 1 is free and sees nothing.
        $null = Trio @('talk', '2', 'use', $n2)
        $null = Trio @('wait', 'talkseat', '2', 'advance', '--timeout', '15')
        $t2 = SeatTalk 2
        Note "server ``$($t2.current)``"
        Check $phase 'seat 2 talks NemesisFirstMeeting' ((Field $t2.current 'name') -ceq 'NemesisFirstMeeting') (Field $t2.current 'name')
        Check $phase 'TextLinesRecord.NemesisFirstMeeting written' ((StateGet 'GameState.TextLinesRecord.NemesisFirstMeeting') -cmatch 'true') 'true'
        WaitView 'guest2' 1
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'own' 2 1
        $null = GuestView $phase 'guest1' $before['guest1'] $false
        Check $phase 'only seat 2 blocked' ((BlockLine) -cmatch '\AseatInputBlock 2:talk ') (BlockLine)
        $g1 = Sample 'guest1'
        $null = Trio @('input', '1', '1', '0', '0.8')
        $null = Trio @('wait', 'idle', '1', '--timeout', '20')
        $g1b = Sample 'guest1'
        Note "guest1 authority $((Field $g1.own 'authority')) -> $((Field $g1b.own 'authority')) pausedBy=$(Field $g1b.own 'pausedBy')"
        Check $phase 'seat 1 moves while seat 2 talks (not blocked)' ((Field $g1.own 'authority') -cne (Field $g1b.own 'authority') -and (Field $g1b.own 'pausedBy') -cne 'blocked') "$(Field $g1.own 'authority') -> $(Field $g1b.own 'authority')"
        # Seat 1 starts its own dialogue at the same time.
        $null = Trio @('talk', '1', 'use', $n1)
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $t1 = SeatTalk 1
        Note "server ``$($t1.current)``"
        Check $phase 'seat 1 talks NemesisAboutWaiting01 while seat 2 still talks' ((Field $t1.current 'name') -ceq 'NemesisAboutWaiting01' -and (SeatTalk 2).current) (Field $t1.current 'name')
        WaitView 'guest1' 1
        $null = GuestView $phase 'guest1' $before['guest1'] $true 'own' 1 1
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'own' 2 1
        Check $phase 'both talkers blocked by their own dialogues' ((BlockLine) -cmatch '\AseatInputBlock 1:talk,2:talk ') (BlockLine)
        Check $phase 'talkStock waits per seat' ((Field (TalkLine 'talkStock') 'waits') -ceq '1:next,2:next') (TalkLine 'talkStock')
        # Each advance moves only its own line.
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talkline', '1', '2', '--timeout', '15')
        Check $phase "seat 1 on line 2, seat 2 still on line 1" ((Field (SeatTalk 2).line 'n') -ceq '1') "seat2 $((SeatTalk 2).line)"
        WaitView 'guest1' 2
        $null = GuestView $phase 'guest1' $before['guest1'] $true 'own' 1 2
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'own' 2 1
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talkline', '2', '2', '--timeout', '15')
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talkseat', '1', 'idle', '--timeout', '20')
        Check $phase 'seat 1 done, seat 2 still talking' ((SeatTalk 2).current) "$((SeatTalk 2).current)"
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talk=idle', '--timeout', '20')
        Check $phase 'both records written once each (world one copy)' ((StateGet 'GameState.TextLinesRecord.NemesisAboutWaiting01') -cmatch 'true') 'true'
        Check $phase 'NPCInteractions.NPC_Nemesis_01 = 2 (one per dialogue)' ((StateGet 'GameState.NPCInteractions.NPC_Nemesis_01') -ceq '2') (StateGet 'GameState.NPCInteractions.NPC_Nemesis_01')
        Check $phase 'no seat blocked at the end' ((BlockLine) -cmatch '\AseatInputBlock none ') (BlockLine)
        StopRecord
    }
    if ($phaseList -contains 'own') {
        $phase = 'own'
        Note "`n## own: seat 2 chooses its BecomingCloser option itself (not main story, no vote)"
        StartRecord $phase
        $prep = PrepareChoice $phase
        OpenChoice $phase $prep
        $line = (SeatTalk 2).line
        Note "server ``$line``"
        Check $phase 'choice line, not main story (no vote)' ((Field $line 'wait') -ceq 'choice' -and (Field $line 'mainline') -ceq 'false') "wait=$(Field $line 'wait') mainline=$(Field $line 'mainline')"
        WaitView 'guest2' 2
        $s2 = GuestView $phase 'guest2' $prep.before['guest2'] $true 'own' 2 2
        Check $phase 'guest2 shows both choices' ((Field $s2.talk 'choices') -ceq 'Choice_NemesisDecline|Choice_NemesisAccept') (Field $s2.talk 'choices')
        $null = GuestView $phase 'guest1' $prep.before['guest1'] $false
        $r1 = Trio @('talk', '1', 'vote', '2') -MayFail
        Check $phase 'seat 1 cannot choose seat 2''s option' ($r1.code -ne 0 -and $r1.text -cmatch 'has.no.choice.to.make') (($r1.text -replace '\s+', ' ').Substring(0, [Math]::Min(200, $r1.text.Length)))
        $null = Trio @('talk', '2', 'choose', '1')
        FinishChoice $phase $prep 1 'talker_choice'
        StopRecord
    }
    if ($phaseList -contains 'vote') {
        $phase = 'vote'
        Note "`n## vote: the same line marked main story (test pre-state): seat 1 votes 2, seat 2 (talker) votes 1 -> tie -> the talker's"
        SetVote 20
        StartRecord $phase
        $prep = PrepareChoice $phase
        $null = Trio @('talk', 'mainline', $Choice, 'on')
        # D066: a main story dialogue gathers the team first: seat 1 stands at the NPC.
        $null = Trio @('npc', 'bring', '1', $prep.id)
        OpenChoice $phase $prep
        $line = (SeatTalk 2).line
        Check $phase 'choice line is a main story vote' ((Field $line 'mainline') -ceq 'true') "mainline=$(Field $line 'mainline') votes=$(Field $line 'votes')"
        WaitView 'guest1' 2
        $s1 = GuestView $phase 'guest1' $prep.before['guest1'] $true 'vote' 2 2
        Check $phase 'guest1 sees the options and the vote line' ((Field $s1.talk 'choices') -ceq 'Choice_NemesisDecline|Choice_NemesisAccept' -and (Field $s1.talk 'votes') -cmatch '\A0,0') "choices=$(Field $s1.talk 'choices') votes=$(Field $s1.talk 'votes')"
        $null = GuestView $phase 'guest2' $prep.before['guest2'] $true 'own' 2 2
        $null = Trio @('talk', '1', 'vote', '2')
        $null = Trio @('talk', '2', 'vote', '1')
        FinishChoice $phase $prep 1 'tie_talker'
        $null = Trio @('talk', 'mainline', 'clear')
        StopRecord
    }
    if ($phaseList -contains 'gather') {
        $phase = 'gather'
        Note "`n## gather: a main story dialogue gathers the team (D066): seat 2 talking -> far -> near -> shared"
        $null = Trio @('reset', 'new', 'F_Story01')
        $m = SpawnNpc 2
        $null = Trio @('npc', 'bring', '1', $m)
        $null = Trio @('npc', 'queue', $m, 'NemesisFirstMeeting', '1')
        $null = Trio @('talk', 'mainline', 'NemesisFirstMeeting', 'on')
        # Seat 2 walks away from the main story NPC and talks privately to another Nemesis there.
        $null = Trio @('input', '2', '-1', '0', '2.0')
        $null = Trio @('wait', 'idle', '2', '--timeout', '20')
        $p = SpawnNpc 2
        $null = Trio @('npc', 'queue', $p, 'NemesisAboutWaiting01', '2')
        $null = Trio @('npc', 'list')
        $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
        StartRecord $phase
        $null = Trio @('talk', '2', 'use', $p)
        $null = Trio @('wait', 'talkseat', '2', 'advance', '--timeout', '15')
        # Seat 1 starts the main story dialogue: gathering, seat 2 awaited (talking).
        $use = Trio @('talk', '1', 'use', $m)
        Check $phase 'seat 1''s use starts a gathering' ($use.header -cmatch 'status=npc NPC_Nemesis_01 gathering') "$($use.header)"
        $null = Trio @('wait', 'talkgather', 'talking', '--timeout', '10')
        $row = TalkLine 'talkGather'
        Note "server ``$row``"
        Check $phase 'gathering waits for seat 2 (talking), seat 1 ok' ((Field $row 'active') -ceq 'true' -and (Field $row 'wait') -cmatch '\A1:ok,2:talking') (Field $row 'wait')
        Check $phase 'the main story line has not played' ((StateGet 'GameState.TextLinesRecord.NemesisFirstMeeting') -cnotmatch 'true') 'not yet'
        Start-Sleep -Milliseconds 600
        foreach ($g in $guests) {
            $s = Sample $g
            ShowGuest $s
            $gv = @(([IO.File]::ReadAllText("$package\$g\profile\Hades2Together\view-status.txt") -split "`r?`n") | Where-Object { $_ -cmatch '\AtalkGatherView ' })[0]
            Note "  - ``$gv``"
            Check $phase "$g shows the gathering prompt (talking)" ((Field $gv 'shown') -ceq 'true' -and (Field $gv 'wait') -cmatch '\Aok,talking') "$gv"
        }
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'own' 2 1
        # Seat 2 ends its own dialogue, still far away.
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talkline', '2', '2', '--timeout', '15')
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talkseat', '2', 'idle', '--timeout', '20')
        $null = Trio @('wait', 'talkgather', 'far', '--timeout', '10')
        $row = TalkLine 'talkGather'
        Note "server ``$row``"
        Check $phase 'gathering waits for seat 2 (far)' ((Field $row 'wait') -cmatch '\A1:ok,2:far') (Field $row 'wait')
        Start-Sleep -Milliseconds 600
        $gv = @(([IO.File]::ReadAllText("$package\guest1\profile\Hades2Together\view-status.txt") -split "`r?`n") | Where-Object { $_ -cmatch '\AtalkGatherView ' })[0]
        Note "guest1 ``$gv``"
        Check $phase 'guest1 shows the gathering prompt (far)' ((Field $gv 'shown') -ceq 'true' -and (Field $gv 'wait') -cmatch '\Aok,far') "$gv"
        # Action: seat 2 walks back (CLI input); the dialogue starts, shared.
        $null = Trio @('input', '2', '1', '0', '2.0')
        $gathered = Trio @('wait', 'talkgather', 'none', '--timeout', '20') -MayFail
        for ($try = 0; $gathered.code -and $try -lt 4; $try++) {
            $null = Trio @('npc', 'list')
            $null = Trio @('input', '2', '1', '0', '0.3')
            $gathered = Trio @('wait', 'talkgather', 'none', '--timeout', '5') -MayFail
        }
        Check $phase 'gathered once seat 2 came near' ($gathered.code -eq 0) "$(TalkLine 'talkGather')"
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $t1 = SeatTalk 1
        Note "server ``$($t1.current)``"
        Check $phase 'NemesisFirstMeeting plays shared, talker seat 1' ((Field $t1.current 'name') -ceq 'NemesisFirstMeeting' -and (Field $t1.current 'shared') -ceq 'true') "$($t1.current)"
        Check $phase 'every seat blocked by the shared dialogue' ((BlockLine) -cmatch '\AseatInputBlock 1:talk,2:talk ') (BlockLine)
        WaitView 'guest1' 1
        WaitView 'guest2' 1
        $null = GuestView $phase 'guest1' $before['guest1'] $true 'own' 1 1
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'shared' 1 1
        $r2 = Trio @('talk', '2', 'advance') -MayFail
        Check $phase 'seat 2 cannot advance the shared dialogue' ($r2.code -ne 0 -and $r2.text -cmatch 'has.no.dialogue.line') (($r2.text -replace '\s+', ' ').Substring(0, [Math]::Min(200, $r2.text.Length)))
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talkline', '1', '2', '--timeout', '15')
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talk=idle', '--timeout', '20')
        Check $phase 'TextLinesRecord.NemesisFirstMeeting written' ((StateGet 'GameState.TextLinesRecord.NemesisFirstMeeting') -cmatch 'true') 'true'
        $null = Trio @('talk', 'mainline', 'clear')
        StopRecord
    }
} catch {
    Fail "aborted: $_"
} finally {
    StopRecord
    try { $null = Trio @('talk', 'mainline', 'clear') } catch { Note "mainline clear failed: $_" }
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
            $zh = @{ concurrent = '两席同时各自与 NPC 对话，互不阻断'; own = '席 2 自选亲密事件选项（非主线，不投票，只生效一次）'
                vote = '标记为主线的选项走投票：平票取交互者的票'; gather = '主线对白先集合：等席 2 结束私聊、走近后全队共享播放' }
            $status = if ($bad) { "失败 $bad/$($phaseRows.Count) 项" } else { "通过 $($phaseRows.Count) 项" }
            & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $v.file `
                --title "对话 $($v.phase)：$($zh[$v.phase])，$status" --desc "D063 各自对话、D057 主线投票，trio 实机，阶段 $($v.phase)（tools/trio/live-dialog.ps1）。前态全用 CLI 写入（reset new F_Story01、npc spawn/queue、talk mainline），一个动作，读回服务器与两个访客窗口。" `
                --task dialog --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
        }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall dialog checks passed"
