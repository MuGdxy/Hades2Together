# Test-only live readback of NPC dialogue on trio (D075 local private
# dialogues, D078 shared dialogues as data on the authority, D057 vote, D066
# gathering; docs/dialogue.md). Takes the lock with a multi-step hold (trio
# reload --owner, held by this script's process); every phase is one
# pre-state (CLI only) + one action under test + polled readbacks of the
# server and both guest windows, recorded (D042):
#   local   reset new F_Story01, a Nemesis next to seat 2 with NemesisFirstMeeting
#           queued for seat 2. Seat 2 uses it: the authority hands the dialogue
#           to guest2 (talkLocal), plays nothing itself; only guest2 plays it
#           (stock narrative, gate talk task), only seat 2 is blocked, seat 1
#           moves; guest2's records reach the authority (seatAck, seatUplink).
#   effect  the Nemesis BecomingCloser choice (not main story) on guest2: seat 2
#           chooses option 1 there; the branch's NPCRewardDrop (A) is sent up
#           and run once by the authority (a drop on the floor or used).
#   exit    Heracles with an exit line queued for seat 2 and another line for
#           seat 1: after seat 2's dialogue the exit waits (seat 1 has not
#           talked); after seat 1's it runs on the authority (lead, D073).
#   shared  a room event's dialogue (npc play, no seat's action): played on the
#           authority as data (no display), every window draws it by keys and
#           every seat is blocked; its records go to every online seat.
#   vote    the BecomingCloser line marked main story: gathered at once (seat 1
#           placed by teleport), shared; seat 1 votes 2, seat 2 votes 1 -> tie ->
#           the initiator's option; the drop once.
#   gather  NemesisFirstMeeting marked main story at Nemesis A; seat 2 talks
#           privately (local) to Nemesis B far away; seat 1 starts at A ->
#           gathering (2: talking); seat 2 ends -> (2: far); teleport -> shared.
# Every guest readback also checks puppets > 0, viewGuard errors delta 0, gate PlayTextLines refused 0.
#   powershell -File tools\trio\live-dialog.ps1 -Out <dir> [-Owner dialog] [-Phases local,effect] [-Publish]
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out, [string]$Owner = 'dialog', [string]$Expect = '45m', [int]$Wait = 3600,
    [string]$Label = 'dialog', [string]$Phases = 'local,effect,exit,shared,vote,gather', [switch]$Publish)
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
    try { return $text | ConvertFrom-Json } catch {}
    # stderr is merged: progress lines (e.g. trio lock's "waiting ...") precede the reply's JSON object.
    $at = $text.IndexOf("`n{")
    if ($at -ge 0) { try { return $text.Substring($at + 1) | ConvertFrom-Json } catch {} }
    return $text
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
        local = Line 'talkLocalView '; voice = Line 'talkViewVoice '; gateTalk = Line 'gateTalk '
        viewParts = Line 'talkViewParts '; localScreen = Line 'talkLocalScreen '
    }
}
function ShowGuest($S) {
    Note "- $($S.guest): ``$($S.talk)``"
    foreach ($p in $S.parts) { Note "  - ``$p``" }
    Note "  - ``$($S.sent)``"
    $own = if ($S.own -and $S.own.Length -gt 300) { $S.own.Substring(0, 300) } else { $S.own }
    Note "  - ``$own``"
    Note "  - puppets=$($S.puppets) viewGuard.errors=$($S.errors) ``$($S.gate)``"
    Note "  - ``$($S.local)`` ``$($S.gateTalk)`` ``$($S.voice)``"
}
# status.txt is rewritten every step: a read can catch it mid-write (empty); retry for up to 2 s.
function ServerTalk() {
    $deadline = [DateTime]::UtcNow.AddSeconds(2)
    do {
        $text = ReadShared "$package\server\profile\Hades2Together\status.txt"
        $lines = @($text -split "`r?`n" | Where-Object { $_ -cmatch '\A(talk|seatInputBlock |seatUplink )' })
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
# Frames cut from the phase's video at marked moments (attachments: the readbacks decide).
$script:marks = @()
function Mark([string]$Name) {
    if ($script:recording -and $script:recordStart) {
        $script:marks += [ordered]@{ phase = $script:recording; name = $Name; at = ([DateTime]::UtcNow - $script:recordStart).TotalSeconds }
    }
}
# D078/lead (run 29 video): after a dialogue ends, nothing of it stays in a guest window (readbacks; frames attached).
function NothingLeft([string]$Phase, [string]$What) {
    Start-Sleep -Milliseconds 800 # the stock portrait _Exit wait (0.3 s) and a status write
    foreach ($g in $guests) {
        $s = Sample $g
        Check $Phase "$g has nothing of the $What dialogue left (talkViewParts alive=0, stock dialogue screen closed)" ((Field $s.viewParts 'alive') -ceq '0' -and (Field $s.localScreen 'open') -ceq 'false') "$($s.viewParts) | $($s.localScreen)"
    }
}
function StartRecord([string]$Phase) {
    $r = Trio @('record', 'start', "$Label-$Phase") -MayFail
    # The video's time 0 is when OBS answered (its start takes seconds), not when the command began.
    $script:recordStart = [DateTime]::UtcNow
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
    # The marked frames of this phase (attachments, judged by the readbacks).
    if ($file -and (Test-Path -LiteralPath $file)) {
        $dir = "$Out\frames"
        $null = New-Item -ItemType Directory -Path $dir -Force
        foreach ($m in @($script:marks | Where-Object { $_.phase -ceq $phase })) {
            $png = "$dir\$phase-$($m.name).png"
            & ffmpeg -v error -y -ss ([Math]::Max(0, $m.at)).ToString([Globalization.CultureInfo]::InvariantCulture) -i $file -frames:v 1 $png 2>$null
            if (Test-Path -LiteralPath $png) { Note "frame ``$png`` ($($m.name), $([Math]::Round($m.at, 1)) s)" }
        }
    }
}

$Choice = 'NemesisBecomingCloserGetFreeItem01'

# One guest window's shared-dialogue view (testing.md rule 9) against what it must show:
# Shown = $true with Mode (own: initiator | shared), By, N; or $false (nothing drawn: a private dialogue is the stock UI's).
function GuestView([string]$Phase, [string]$Guest, $Before, [bool]$Shown, [string]$Mode = '', [int]$By = 0, [int]$N = 0) {
    $s = Sample $Guest
    ShowGuest $s
    if ($Shown) {
        Check $Phase "$Guest draws seat $By's shared line $N ($Mode)" ((Field $s.talk 'shown') -ceq 'true' -and (Field $s.talk 'mode') -ceq $Mode -and
            (Field $s.talk 'by') -ceq "$By" -and (Field $s.talk 'n') -ceq "$N") "shown=$(Field $s.talk 'shown') mode=$(Field $s.talk 'mode') by=$(Field $s.talk 'by') n=$(Field $s.talk 'n') key=$(Field $s.talk 'key')"
        Check $Phase "$Guest components exist" (@($s.parts | Where-Object { $_ -cmatch 'exists=false' }).Count -eq 0 -and $s.parts.Count -gt 0) "$($s.parts.Count) parts"
    } else {
        Check $Phase "$Guest draws no shared dialogue" ((Field $s.talk 'shown') -cne 'true') "shown=$(Field $s.talk 'shown')"
    }
    Check $Phase "$Guest puppets > 0" ($s.puppets -gt 0) "$($s.puppets)"
    Check $Phase "$Guest viewGuard errors delta 0" ($null -ne $s.errors -and $s.errors -eq $Before.errors) "$($Before.errors) -> $($s.errors)"
    Check $Phase "$Guest gate refused PlayTextLines 0 (outside a private dialogue)" ((Field $s.gate 'PlayTextLines') -ceq '0' -and (Field $s.gate 'PlayTextLine') -ceq '0') "$(Field $s.gate 'PlayTextLines')/$(Field $s.gate 'PlayTextLine')"
    return $s
}
function WaitView([string]$Guest, [int]$N) {
    $seat = $Guest.Substring(5)
    $null = Trio @('wait', 'talkview', $seat, "$N", '--timeout', '10')
}
function SpawnNpc([int]$Seat, [string]$Variant = '', [string]$Name = 'NPC_Nemesis_01') {
    $words = @('npc', 'spawn', $Name, "$Seat") + $(if ($Variant) { @($Variant) } else { @() })
    $r = Trio $words
    if ($r.header -cnotmatch ' id=(\d+)') { throw "npc spawn: no id in $($r.header)" }
    return $Matches[1]
}
function SeatTalk([int]$Seat) {
    return [ordered]@{ current = TalkLine "talkCurrent seat=$Seat"; line = TalkLine "talkLine seat=$Seat"; last = TalkLine "talkLast seat=$Seat"; lastLine = TalkLine "talkLastLine seat=$Seat" }
}
function BlockLine() { return TalkLine 'seatInputBlock' }
# The server's last private dialogue call of a seat (talkLocal id= seat= ...).
function LocalCall([int]$Seat) { return @(ServerTalk | Where-Object { $_ -cmatch "\AtalkLocal id=\d+ seat=$Seat " })[-1] }
function NpcRow([string]$Id) { return @(ServerTalk | Where-Object { $_ -cmatch "\AtalkNpc id=$Id " })[0] }
function Personal([int]$Seat) { return @(ServerTalk | Where-Object { $_ -cmatch "\AseatUplink seat=$Seat " })[0] }
# D053: wait (state, not time) until every guest draws a puppet of that NPC (the speaker of a private dialogue).
function WaitNpcPuppet([string]$Name, [int]$Seconds = 10) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $all = $true
        foreach ($g in $guests) {
            $text = ReadShared "$package\$g\profile\Hades2Together\view-status.txt"
            if ($text -cnotmatch "(?m)^puppet k=\S+ c=unit n=$Name\b") { $all = $false }
        }
        if ($all) { return $true }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}
function NpcPresent([string]$Id) {
    $r = Trio @('npc', 'list')
    return [bool](@($r.rows | Where-Object { $_ -is [string] -and $_ -cmatch " id=$Id " }).Count)
}
# The seat's private dialogue is played on its guest: advance it there (trio talk -> Client:talk -> the
# guest's stock line, reply to=local) until the server's call is done.
function AdvanceLocal([int]$Seat, [int]$Max = 12) {
    for ($i = 0; $i -lt $Max; $i++) {
        $w = Trio @('wait', 'talklocal', "$Seat", 'done', '--timeout', '1') -MayFail
        if ($w.code -eq 0) { return $true }
        $null = Trio @('talk', "$Seat", 'advance') -MayFail
        Start-Sleep -Milliseconds 600
    }
    $w = Trio @('wait', 'talklocal', "$Seat", 'done', '--timeout', '10') -MayFail
    return $w.code -eq 0
}
# Choose option k on the seat's own stock choice line (advancing until it shows).
function ChooseLocal([int]$Seat, [int]$K, [int]$Max = 10) {
    for ($i = 0; $i -lt $Max; $i++) {
        $r = Trio @('talk', "$Seat", 'choose', "$K") -MayFail
        if ($r.code -eq 0) { return $true }
        $null = Trio @('talk', "$Seat", 'advance') -MayFail
        Start-Sleep -Milliseconds 800
    }
    return $false
}

# The Nemesis BecomingCloser choice line for seat 2 (pre-state: the line and its prerequisite).
function PrepareChoice([string]$Phase) {
    $null = Trio @('reset', 'new', 'F_Story01')
    # The prerequisite is seat 2's own record (D068-1): perseat's partition-aware state set (SeatPersonalApply).
    $null = Trio @('state', 'set', '--seat', '2', 'GameState.TextLinesChoiceRecord.NemesisPostCombatBecomingCloser01=Choice_NemesisAccept')
    # The choice line is in the stock NemesisRandomEvent variant (EncounterData_Story.lua:1972).
    $id = SpawnNpc 2 'NemesisRandomEvent'
    $null = Trio @('npc', 'queue', $id, $Choice, '2')
    Check $Phase 'every guest draws the NPC' (WaitNpcPuppet 'NPC_Nemesis_01') 'puppet'
    $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
    return [ordered]@{ id = $id; before = $before; pickups = (Pickups) }
}
# The branch drop of option 1 (Decline: NPCRewardDrop), once: on the floor or used.
function DropOnce([string]$Phase, $Prep) {
    $deadline = [DateTime]::UtcNow.AddSeconds(8)
    do { $p = Pickups; if ($p.count -gt $Prep.pickups.count -or $p.uses -gt $Prep.pickups.uses) { break }; Start-Sleep -Milliseconds 500 } while ([DateTime]::UtcNow -lt $deadline)
    Start-Sleep -Seconds 2 # a second drop would come within the stock Interval (0.5 s)
    $p = Pickups
    Check $Phase 'branch reward function ran once on the authority (NPCRewardDrop)' ($p.drops -eq $Prep.pickups.drops + 1) "$($Prep.pickups.drops) -> $($p.drops) $($p.row)"
    $onFloor = $p.count - $Prep.pickups.count; $used = $p.uses - $Prep.pickups.uses
    Check $Phase 'branch reward took effect once (on the floor or used)' ($onFloor + $used -eq 1) "floor +$onFloor used +$used $($p.row)"
}

$script:recording = $null
$config0 = $null
$held = Trio @('reload', '--owner', $Owner, '--expect', $Expect, '--wait', "$Wait")
# multitrio: the pool may place the hold on any idle set; every later trio command
# of this script (child processes) and the package path go to that set's store.
if (!$held.store) { throw "trio reload gave no store of the held set: $held" }
if ($held.store) {
    $env:H2T_TRIO_ROOT = $held.store
    $package = Join-Path $held.store 'package'
    Note "held set trio=$($held.trio) store ``$($held.store)``"
}
try {
    $config0 = Trio @('config')
    $phaseList = $Phases -split ','

    if ($phaseList -contains 'local') {
        $phase = 'local'
        Note "`n## local: seat 2's private dialogue plays on guest2 only; its records reach the authority (D075)"
        $null = Trio @('reset', 'new', 'F_Story01')
        $n = SpawnNpc 2
        $null = Trio @('npc', 'queue', $n, 'NemesisFirstMeeting', '2')
        Check $phase 'every guest draws the NPC (its puppet speaks the private dialogue)' (WaitNpcPuppet 'NPC_Nemesis_01') 'puppet'
        $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
        $p0 = Personal 2
        StartRecord $phase
        Mark 'before'
        $use = Trio @('talk', '2', 'use', $n)
        Check $phase 'seat 2''s use hands the dialogue to its guest' ($use.header -cmatch 'status=npc NPC_Nemesis_01 local') "$($use.header)"
        $null = Trio @('wait', 'talklocal', '2', 'open', '--timeout', '10')
        $null = Trio @('wait', 'talklocalview', '2', 'playing', '--timeout', '10')
        $call = LocalCall 2
        Note "server ``$call``"
        Check $phase 'server: an open call for seat 2 (NemesisFirstMeeting)' ((Field $call 'state') -ceq 'open' -and (Field $call 'name') -ceq 'NemesisFirstMeeting') "$call"
        Check $phase 'server: no shared dialogue, the authority plays nothing' (-not (TalkLine 'talkCurrent') -and (Field (TalkLine 'talkStock') 'playing') -ceq 'false') "$(TalkLine 'talk')"
        Check $phase 'only seat 2 blocked' ((BlockLine) -cmatch '\AseatInputBlock 2:[^ ,]*talk[^ ,]* ') (BlockLine)
        $s2 = Sample 'guest2'; $s1 = Sample 'guest1'
        ShowGuest $s2; ShowGuest $s1
        Check $phase 'guest2 plays it with the stock narrative (gate talk task)' ((Field $s2.local 'playing') -ceq 'true' -and (Field $s2.local 'name') -ceq 'NemesisFirstMeeting' -and [int](Field $s2.gateTalk 'PlayTextLines') -ge 1) "$($s2.local) | $($s2.gateTalk)"
        Check $phase 'guest2 speaker is the NPC puppet' ([int](Field $s2.local 'speaker') -gt 0) "speaker=$(Field $s2.local 'speaker')"
        Check $phase 'guest1 plays nothing' ((Field $s1.local 'playing') -cne 'true' -and (Field $s1.talk 'shown') -cne 'true') "$($s1.local)"
        foreach ($g in $guests) { $null = GuestView $phase $g $before[$g] $false }
        $g1 = Sample 'guest1'
        $null = Trio @('input', '1', '1', '0', '0.8')
        $null = Trio @('wait', 'idle', '1', '--timeout', '20')
        $g1b = Sample 'guest1'
        Check $phase 'seat 1 moves while seat 2 talks' ((Field $g1.own 'authority') -cne (Field $g1b.own 'authority') -and (Field $g1b.own 'pausedBy') -cne 'blocked') "$(Field $g1.own 'authority') -> $(Field $g1b.own 'authority')"
        # The action: seat 2 advances its own line on guest2 until the dialogue ends.
        Check $phase 'seat 2 advanced its dialogue to the end on guest2' (AdvanceLocal 2) "$(LocalCall 2)"
        $call = LocalCall 2
        $p = Personal 2
        Note "server ``$call``"; Note "server ``$p``"
        Check $phase 'server: call done with the records version' ((Field $call 'state') -ceq 'done' -and [int](Field $call 'v') -ge 1) "$call"
        Check $phase 'server: seat 2''s personal records applied, nothing refused' ([int](Field $p 'v') -gt [int]$(if ($p0) { Field $p0 'v' } else { 0 }) -and [int](Field $p 'applied') -gt 0 -and (Field $p 'rejected') -ceq '0') "$p"
        $rec = @(ServerTalk | Where-Object { $_ -cmatch '\AtalkRecord id=\d+ seat=2 kind=local name=NemesisFirstMeeting ' })[-1]
        Note "server ``$rec``"
        Check $phase 'TextLinesRecord.NemesisFirstMeeting in seat 2''s own partition only (D068-1)' ((Field $rec 'text') -ceq '1:none,2:true') "$rec"
        Start-Sleep -Milliseconds 600
        $s2 = Sample 'guest2'
        Check $phase 'guest2: sent and acknowledged' ((Field $s2.local 'state') -ceq 'sent' -and [int](Field $s2.local 'ops') -gt 0 -and (Field $s2.local 'acked') -ceq (Field $s2.local 'commitV')) "$($s2.local)"
        Check $phase 'guest2 gate closed after the dialogue' ((Field $s2.gateTalk 'active') -ceq 'false') "$($s2.gateTalk)"
        Check $phase 'no seat blocked at the end' ((BlockLine) -cmatch '\AseatInputBlock none ') (BlockLine)
        NothingLeft $phase 'private'
        Mark 'after'
        StopRecord
    }
    if ($phaseList -contains 'effect') {
        $phase = 'effect'
        Note "`n## effect: seat 2 chooses on its own guest; the branch's NPCRewardDrop (A) runs once on the authority"
        $prep = PrepareChoice $phase
        StartRecord $phase
        Mark 'before'
        $use = Trio @('talk', '2', 'use', $prep.id)
        Check $phase 'a private dialogue (not main story)' ($use.header -cmatch 'status=npc NPC_Nemesis_01 local') "$($use.header)"
        $null = Trio @('wait', 'talklocalview', '2', 'playing', '--timeout', '10')
        Check $phase 'seat 2 chose option 1 on its own stock choice line' (ChooseLocal 2 1) "$((Sample 'guest2').local)"
        Check $phase 'the dialogue ended' (AdvanceLocal 2) "$(LocalCall 2)"
        $call = LocalCall 2
        Note "server ``$call``"
        Check $phase 'server ran NPCRewardDrop (A) once, checked against the stock line data' ((Field $call 'effects') -cmatch '(\A|,)NPCRewardDrop:A:ran(,|\z)' -and (Field $call 'effects') -cnotmatch 'repeated') "$(Field $call 'effects')"
        DropOnce $phase $prep
        $rec = @(ServerTalk | Where-Object { $_ -cmatch "\AtalkRecord id=\d+ seat=2 kind=local name=$Choice " })[-1]
        Note "server ``$rec``"
        Check $phase "TextLinesChoiceRecord.$Choice in seat 2's own partition only" ((Field $rec 'choice') -ceq '1:none,2:Choice_NemesisDecline') "$rec"
        $s2 = Sample 'guest2'
        ShowGuest $s2
        Check $phase 'guest2 sent the effect, did not run it' ((Field $s2.local 'effects') -cmatch 'NPCRewardDrop:A:sent' -and (Field $s2.local 'inputs') -cmatch 'choose:1') "$($s2.local)"
        $null = GuestView $phase 'guest1' $prep.before['guest1'] $false
        NothingLeft $phase 'private'
        Mark 'after'
        StopRecord
    }
    if ($phaseList -contains 'exit') {
        $phase = 'exit'
        Note "`n## exit: Heracles' exit waits until every online seat has talked with him (lead, D073)"
        $null = Trio @('reset', 'new', 'F_Story01')
        $h = SpawnNpc 2 '' 'NPC_Heracles_01'
        $null = Trio @('npc', 'queue', $h, 'HeraclesFieldAboutEphyra01', '2')
        $null = Trio @('npc', 'queue', $h, 'HeraclesFieldAboutWitches01', '1')
        $null = Trio @('teleport', '1', 'near', $h, '120')
        $null = Trio @('teleport', '2', 'near', $h, '100')
        Check $phase 'every guest draws Heracles' (WaitNpcPuppet 'NPC_Heracles_01') 'puppet'
        StartRecord $phase
        $null = Trio @('talk', '2', 'use', $h)
        Check $phase 'seat 2''s dialogue ended' (AdvanceLocal 2) "$(LocalCall 2)"
        $c2 = LocalCall 2
        $row = NpcRow $h
        Note "server ``$c2``"; Note "server ``$row``"
        Check $phase 'HeraclesExit deferred: seat 1 has not talked with him' ((Field $c2 'effects') -cmatch 'HeraclesExit:exit:deferred' -and (Field $row 'exitsWaiting') -cmatch 'HeraclesExit@2') "$row"
        Check $phase 'Heracles still in the room' (NpcPresent $h) 'present'
        $null = Trio @('talk', '1', 'use', $h)
        Check $phase 'seat 1''s dialogue ended' (AdvanceLocal 1) "$(LocalCall 1)"
        Start-Sleep -Seconds 1
        $row = NpcRow $h
        $c2 = @(ServerTalk | Where-Object { $_ -cmatch "\AtalkLocal id=$(Field $c2 'id') " })[0]
        Note "server ``$row``"; Note "server ``$c2``"
        Check $phase 'every online seat talked: the exit ran on the authority' ((Field $row 'talked') -cmatch '1' -and (Field $row 'talked') -cmatch '2' -and (Field $row 'exitsWaiting') -ceq 'none' -and (Field $c2 'effects') -cmatch 'HeraclesExit:exit:ran') "$row | $(Field $c2 'effects')"
        Start-Sleep -Seconds 6 # HeraclesExit waits WaitTime + 1.55 s before he goes (stock)
        Note "Heracles present after the exit (stock decides with SkipIfStillInteractable): $(NpcPresent $h)"
        StopRecord
    }
    if ($phaseList -contains 'shared') {
        $phase = 'shared'
        Note "`n## shared: a room event's dialogue runs on the authority as data; every window draws it; records to every seat"
        $null = Trio @('reset', 'new', 'F_Story01')
        $n = SpawnNpc 1
        $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
        StartRecord $phase
        Mark 'before'
        $null = Trio @('npc', 'play', $n, 'NemesisAboutWaiting01')
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $cur = TalkLine 'talkCurrent'
        Note "server ``$cur``"
        Check $phase 'shared, the representative seat (1) initiates' ((Field $cur 'shared') -ceq 'true' -and (Field $cur 'seat') -ceq '1' -and (Field $cur 'name') -ceq 'NemesisAboutWaiting01') "$cur"
        Check $phase 'the authority drew nothing (display skipped, switch off)' ((Field (TalkLine 'talk') 'counts') -cmatch 'displaySkipped:\d+' -and (Field (TalkLine 'talkStock') 'playing') -ceq 'true') "$(TalkLine 'talk')"
        Check $phase 'every seat blocked' ((BlockLine) -cmatch '\AseatInputBlock 1:[^ ,]*talk[^ ,]*,2:[^ ,]*talk[^ ,]* ') (BlockLine)
        WaitView 'guest1' 1; WaitView 'guest2' 1
        $s1 = GuestView $phase 'guest1' $before['guest1'] $true 'own' 1 1
        $s2 = GuestView $phase 'guest2' $before['guest2'] $true 'shared' 1 1
        Check $phase 'both windows asked the stock to play the line''s voice (PlaySpeechCue)' ([int](Field $s1.voice 'calls') -ge 1 -and [int](Field $s2.voice 'calls') -ge 1) "$($s1.voice) | $($s2.voice)"
        $r2 = Trio @('talk', '2', 'advance') -MayFail
        Check $phase 'seat 2 cannot advance it' ($r2.code -ne 0 -and $r2.text -cmatch 'has.no.dialogue.line') (($r2.text -replace '\s+', ' ').Substring(0, [Math]::Min(200, $r2.text.Length)))
        for ($i = 0; $i -lt 6; $i++) {
            $w = Trio @('wait', 'talk=idle', '--timeout', '1') -MayFail
            if ($w.code -eq 0) { break }
            $null = Trio @('talk', '1', 'advance') -MayFail
            Start-Sleep -Milliseconds 500
        }
        $null = Trio @('wait', 'talk=idle', '--timeout', '10')
        NothingLeft $phase 'shared'
        Mark 'after'
        $ev = @(ServerTalk | Where-Object { $_ -cmatch '\AtalkMainline id=\d+ name=NemesisAboutWaiting01 kind=shared ' })[-1]
        Note "server ``$ev``"
        Check $phase 'records written for every online seat (lead ③)' ((Field $ev 'present') -ceq '1,2' -and (Field $ev 'applied') -cmatch '\A1@\d+,2@\d+\z' -and (Field $ev 'records') -cmatch 'TextLinesRecord.NemesisAboutWaiting01') "$ev"
        StopRecord
    }
    if ($phaseList -contains 'vote') {
        $phase = 'vote'
        Note "`n## vote: the BecomingCloser line marked main story: gathered, shared, seat 1 votes 2, seat 2 votes 1 -> tie -> the initiator's"
        SetVote 20
        $prep = PrepareChoice $phase
        $null = Trio @('talk', 'mainline', $Choice, 'on')
        $null = Trio @('teleport', '1', 'near', $prep.id, '100')
        StartRecord $phase
        $use = Trio @('talk', '2', 'use', $prep.id)
        # Seat 1 already stands at the NPC: the gathering is ready within the use (started) or a moment later.
        $gr = TalkLine 'talkGather'
        Check $phase 'a main story dialogue gathers (ready at once: every seat near)' ($use.header -cmatch 'status=npc NPC_Nemesis_01 (gathering|started)' -and (Field $gr 'result') -cin 'ready', 'none') "$($use.header) | $gr"
        $null = Trio @('wait', 'talkseat', '2', 'advance', '--timeout', '15')
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talkseat', '2', 'choice', '--timeout', '15')
        $line = (SeatTalk 2).line
        Check $phase 'the choice line is a main story vote' ((Field $line 'mainline') -ceq 'true') "$line"
        WaitView 'guest1' 2
        $s1 = GuestView $phase 'guest1' $prep.before['guest1'] $true 'shared' 2 2
        Check $phase 'guest1 sees the options and the vote line' ((Field $s1.talk 'choices') -ceq 'Choice_NemesisDecline|Choice_NemesisAccept' -and (Field $s1.talk 'votes') -cmatch '\A0,0') "choices=$(Field $s1.talk 'choices') votes=$(Field $s1.talk 'votes')"
        $null = GuestView $phase 'guest2' $prep.before['guest2'] $true 'own' 2 2
        $null = Trio @('talk', '1', 'vote', '2')
        $null = Trio @('talk', '2', 'vote', '1')
        $null = Trio @('wait', 'talkseat', '2', 'decided', '--timeout', '30')
        $null = Trio @('wait', 'talkline', '2', '3', '--timeout', '15')
        $last = (SeatTalk 2).lastLine
        Note "server ``$last``"
        Check $phase 'tie -> the initiator''s option 1' ((Field $last 'result') -ceq '1' -and (Field $last 'reason') -ceq 'tie_talker') "$last"
        WaitView 'guest2' 3
        $null = Trio @('talk', '2', 'advance')
        $null = Trio @('wait', 'talk=idle', '--timeout', '20')
        NothingLeft $phase 'voted'
        $rec = @(ServerTalk | Where-Object { $_ -cmatch "\AtalkRecord id=\d+ seat=2 kind=shared name=$Choice " })[-1]
        Note "server ``$rec``"
        Check $phase "TextLinesChoiceRecord.$Choice is world: every seat reads the decided option" ((Field $rec 'choice') -ceq 'world:Choice_NemesisDecline') "$rec"
        DropOnce $phase $prep
        $null = Trio @('talk', 'mainline', 'clear')
        StopRecord
    }
    if ($phaseList -contains 'gather') {
        $phase = 'gather'
        Note "`n## gather: a main story dialogue gathers the team (D066): seat 2 talking (locally) -> far -> near -> shared"
        $null = Trio @('reset', 'new', 'F_Story01')
        $m = SpawnNpc 2
        $null = Trio @('teleport', '1', 'near', $m, '100')
        $null = Trio @('npc', 'queue', $m, 'NemesisFirstMeeting', '1')
        $null = Trio @('talk', 'mainline', 'NemesisFirstMeeting', 'on')
        $null = Trio @('teleport', '2', 'near', $m, '900')
        $p = SpawnNpc 2
        $null = Trio @('npc', 'queue', $p, 'NemesisAboutWaiting01', '2')
        Check $phase 'every guest draws the NPCs' (WaitNpcPuppet 'NPC_Nemesis_01') 'puppet'
        $before = @{}; foreach ($g in $guests) { $before[$g] = Sample $g }
        StartRecord $phase
        $null = Trio @('talk', '2', 'use', $p)
        $null = Trio @('wait', 'talklocal', '2', 'open', '--timeout', '10')
        $use = Trio @('talk', '1', 'use', $m)
        Check $phase 'seat 1''s use starts a gathering' ($use.header -cmatch 'status=npc NPC_Nemesis_01 gathering') "$($use.header)"
        $null = Trio @('wait', 'talkgather', 'talking', '--timeout', '10')
        $row = TalkLine 'talkGather'
        Check $phase 'gathering waits for seat 2 (talking on its guest)' ((Field $row 'wait') -cmatch '\A1:ok,2:talking') (Field $row 'wait')
        Start-Sleep -Milliseconds 600
        foreach ($g in $guests) {
            $gv = @(([IO.File]::ReadAllText("$package\$g\profile\Hades2Together\view-status.txt") -split "`r?`n") | Where-Object { $_ -cmatch '\AtalkGatherView ' })[0]
            Note "  - ``$gv``"
            Check $phase "$g shows the gathering prompt (talking)" ((Field $gv 'shown') -ceq 'true' -and (Field $gv 'wait') -cmatch '\Aok,talking') "$gv"
        }
        Check $phase 'seat 2 ended its private dialogue' (AdvanceLocal 2) "$(LocalCall 2)"
        $null = Trio @('wait', 'talkgather', 'far', '--timeout', '10')
        Check $phase 'gathering waits for seat 2 (far)' ((Field (TalkLine 'talkGather') 'wait') -cmatch '\A1:ok,2:far') (TalkLine 'talkGather')
        $tp = Trio @('teleport', '2', 'near', $m, '100')
        Check $phase 'seat 2 placed within use reach' ($tp.teleport -cmatch 'inReach=true') "$($tp.teleport)"
        $null = Trio @('wait', 'talkgather', 'none', '--timeout', '10')
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $cur = (SeatTalk 1).current
        Check $phase 'NemesisFirstMeeting plays shared, initiator seat 1' ((Field $cur 'name') -ceq 'NemesisFirstMeeting' -and (Field $cur 'shared') -ceq 'true') "$cur"
        Check $phase 'every seat blocked by the shared dialogue' ((BlockLine) -cmatch '\AseatInputBlock 1:[^ ,]*talk[^ ,]*,2:[^ ,]*talk[^ ,]* ') (BlockLine)
        WaitView 'guest1' 1; WaitView 'guest2' 1
        $null = GuestView $phase 'guest1' $before['guest1'] $true 'own' 1 1
        $null = GuestView $phase 'guest2' $before['guest2'] $true 'shared' 1 1
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talkline', '1', '2', '--timeout', '15')
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talk=idle', '--timeout', '20')
        NothingLeft $phase 'gathered'
        $rec = @(ServerTalk | Where-Object { $_ -cmatch '\AtalkRecord id=\d+ seat=1 kind=shared name=NemesisFirstMeeting ' })[-1]
        Note "server ``$rec``"
        Check $phase 'TextLinesRecord.NemesisFirstMeeting (main story, world): every seat reads it' ((Field $rec 'text') -ceq 'world:true') "$rec"
        $null = Trio @('talk', 'mainline', 'clear')
        StopRecord
    }
} catch {
    Fail "aborted: $_"
} finally {
    StopRecord
    # The three instances' game logs and status files as they were at the end (before the final reset).
    try {
        $logs = "$Out\logs"
        $null = New-Item -ItemType Directory -Path $logs -Force
        foreach ($inst in @('server') + $guests) {
            foreach ($rel in @('Ship\Hades II.log', 'profile\Hades2Together\status.txt', 'profile\Hades2Together\view-status.txt')) {
                $src = "$package\$inst\$rel"
                if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination "$logs\$inst-$(Split-Path $rel -Leaf)" -Force }
            }
        }
    } catch { Note "log copy failed: $_" }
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
            $zh = @{ local = '席 2 的私聊在它自己的窗口里按原版播放，记录作为个人增量交给权威'
                effect = '席 2 在自己窗口选选项，分支的掉落由权威核对后执行一次'
                exit = 'NPC 离场要等每个在线席都聊过：先聊的人不能剥夺别人的私聊'
                shared = '房间事件对白在权威上只推进状态，各窗口按键呈现，记录写入每一席'
                vote = '标记为主线的选项走投票：平票取发起者的票'; gather = '主线对白先集合：等席 2 结束私聊、走近后全队共享播放' }
            $status = if ($bad) { "失败 $bad/$($phaseRows.Count) 项" } else { "通过 $($phaseRows.Count) 项" }
            & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $v.file `
                --title "对话 $($v.phase)：$($zh[$v.phase])，$status" --desc "D075 私聊本地播放、D078 权威不做显示、D057 主线投票、D066 集合，trio 实机，阶段 $($v.phase)（tools/trio/live-dialog.ps1）。前态全用 CLI 写入（reset new F_Story01、npc spawn/queue/play、teleport、talk mainline），一个动作，读回服务器与两个访客窗口。" `
                --task dialog --key "dialog-$($v.phase)" --readbacks $rb --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
        }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall dialog checks passed"
