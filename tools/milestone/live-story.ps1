# Story scenes live readbacks on the resident trio (M0 G11-G13, docs/story.md).
# Every edge is pre-state (reset new / state set / CLI pre-state, D035) -> one
# action -> post-state polled back on the server and both guests (D038/D053;
# docs/testing.md rule 9: puppets drawn, viewGuard errors +0).
#   quest      4.3 view (CLI), view on guest 2's own Fated List (hub claim), cash out (CLI), a second
#              cash out from guest 1's own list (refused: cashed out once)
#   flashback  9.4 the remembrance: entry with seat 2 as initiator; young Melinoe's dialogue ends it
#   credits    10.1-10.2 EndCredits01: the finale, the scroll on every window, the true ending and the Hub
#   .\tools\h2t.ps1 trio run --owner story --expect 30m --cmd "& .\tools\milestone\live-story.ps1 -Out <dir> -Only quest,flashback,credits"
param([string]$Out = "$env:TEMP\h2t-story", [string[]]$Only = @('quest'), [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Out 'files') | Out-Null
. "$PSScriptRoot\live-common.ps1"
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$videos = New-Object Collections.Generic.List[object]
if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }

# A status file the game may be writing right now: shared read, retried for up to 2 s.
function ProfileFile([string]$Instance, [string]$Name) {
    $path = "$package\$Instance\profile\Hades2Together\$Name"
    if (!(Test-Path -LiteralPath $path)) { return '' }
    $until = [DateTime]::UtcNow.AddSeconds(2)
    while ($true) {
        try {
            $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
            try { return ((New-Object IO.StreamReader($stream)).ReadToEnd()).Trim() } finally { $stream.Dispose() }
        } catch { if ([DateTime]::UtcNow -ge $until) { throw } ; Start-Sleep -Milliseconds 50 }
    }
}
function Snap([string]$Tag) {
    foreach ($pair in @(@('server', 'status.txt'), @('server', 'dual-reset-status.txt'), @('guest1', 'view-status.txt'), @('guest2', 'view-status.txt'))) {
        [IO.File]::WriteAllText((Join-Path $Out "files\$Tag-$($pair[0])-$($pair[1])"), (ProfileFile $pair[0] $pair[1]), $utf8)
    }
}
# The first line with this prefix (polled while the file is rewritten).
function StatusLine([string]$Instance, [string]$File, [string]$Prefix, [int]$Seconds = 5) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = @((ProfileFile $Instance $File) -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line) { return $line }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $until)
    return $null
}
function ServerLine([string]$Prefix) { return StatusLine 'server' 'status.txt' $Prefix }
function GuestLine([int]$Seat, [string]$Prefix) { return StatusLine "guest$Seat" 'view-status.txt' $Prefix }
function Field([string]$Line, [string]$Name) { if ($Line -cmatch "(?:\A| )$Name=(\S+)") { return $Matches[1] }; return $null }
function Num($v) { if ("$v" -match '\A-?[0-9.]+\z') { return [double]"$v" }; return 0 }
# Rule 9: the window draws (puppets), no view guard errors since the baseline.
function Guard([int]$Seat) { return Num (Field (GuestLine $Seat 'viewGuard ') 'errors') }
function Puppets([int]$Seat) { return Num (Field (GuestLine $Seat 'puppets count=') 'count') }
function Rule9([hashtable]$Base, [string]$Tag) {
    $p1, $p2 = (Puppets 1), (Puppets 2)
    $d1, $d2 = ((Guard 1) - $Base.g1), ((Guard 2) - $Base.g2)
    $ok = @((Check ($p1 -gt 0 -and $p2 -gt 0) "$Tag rule 9: both windows draw puppets ($p1, $p2)"),
        (Check ($d1 -le 0 -and $d2 -le 0) "$Tag rule 9: viewGuard errors +$d1 / +$d2")) -notcontains $false
    return @($ok, "木偶 $p1/$p2，viewGuard +$d1/+$d2")
}
function Baseline { return @{ g1 = (Guard 1); g2 = (Guard 2) } }
function Hub([int]$Seat, [string]$Path) { return "$((Trio @('hub', 'get', "$Seat", $Path) -Soft).reply)" }
function WaitHub([int]$Seat, [string]$Path, [string]$Pattern, [int]$Seconds = 30) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { $v = Hub $Seat $Path; if ($v -cmatch $Pattern) { return $v }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    return $v
}
function SeatValue([int]$Seat, [string]$Path) { return "$((Trio @('state', 'get', '--seat', "$Seat", $Path)).values.$Path)" }
function StoryRows { return "$((Trio @('story', 'status')).rows -join ' | ')" }

function Section([string]$Label, [scriptblock]$Body) {
    if ($Only -notcontains $Label -and $Only -notcontains 'all') { return }
    Note "`n# section $Label"
    $before = $script:failures.Count
    if (!$NoRecord) { $null = Trio @('record', 'start', "story-$Label") -Soft }
    try { & $Body } catch { Note "**ERROR** $Label`: $($_.Exception.Message)"; $script:failures += "$Label error" }
    finally {
        if (!$NoRecord) {
            $stop = Trio @('record', 'stop') -Soft
            $videos.Add([ordered]@{ label = "story-$Label"; ok = ($script:failures.Count -eq $before); stop = $stop })
            [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $videos.ToArray() -Depth 6), $utf8)
        }
        Save-Rows
    }
}

# ---- quest: the Fated List (M0 4.3; D060-2, D068-3) --------------------------------------------
$Q = 'QuestUnlockMoros'
# Pre-state: the Crossroads after a night (local mode), the Fated List unlocked (QuestLogUnlocked:
# the incantation and Moros's line, RequirementsData.lua:93-101), this night without
# MorosGrantsQuestLog (the quest is listed, QuestData.lua:166-171). complete: Moros met.
function QuestPre([bool]$Complete) {
    $set = @('reset', 'new', 'Hub_Main', '--preset', 'P1-pre', '--night', 'F_Combat05',
        '--set', 'GameState.WorldUpgrades.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true',
        '--set', 'GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true', '--set', 'GameState.WorldUpgradesRevealed.WorldUpgradeQuestLog=true',
        '--set', 'GameState.TextLinesRecord.MorosGrantsQuestLog=true')
    if ($Complete) { $set += @('--set', 'GameState.TextLinesRecord.MorosFirstMeeting=true') }
    $null = Trio $set
    $null = Trio @('wait', 'map=Hub_Main', '--timeout', '60')
    $null = Trio @('wait', 'guests=Hub_Main', '--timeout', '90')
    $null = Trio @('wallet', 'set', '1', 'GiftPoints', '0')
    $null = Trio @('wallet', 'set', '2', 'GiftPoints', '0')
}
Section 'quest' {
    Note "## Q1 (M0 4.3) seat 1 views $Q (CLI)"
    QuestPre $false
    $b = Baseline
    $pre = "$(Hub 1 "QuestsViewed.$Q") / $(Hub 2 "QuestsViewed.$Q")"
    $r = Trio @('questlog', '1', 'view', $Q)
    $g1 = WaitHub 1 "QuestsViewed.$Q" 'value=true'; $g2 = WaitHub 2 "QuestsViewed.$Q" 'value=true'
    $srv = (Read-State @("GameState.QuestsViewed.$Q"))["GameState.QuestsViewed.$Q"]
    $r9 = Rule9 $b 'Q1'
    $ok = @((Check ($srv -ceq 'true') "Q1 server QuestsViewed.$Q=$srv"),
        (Check ("$($r.rows)" -cmatch "last=view:viewed seat=1 quest=$Q") "Q1 server questLog ($($r.rows))"),
        (Check ($g1 -cmatch 'value=true' -and $g2 -cmatch 'value=true') "Q1 both windows' world holds the view ($g1; $g2)"), $r9[0]) -notcontains $false
    Row 'Q1 4.3 命运之书查看（CLI）' "十字路口本地模式，命运之书已解锁，$Q 已列出未看（访客 $pre）" "trio questlog 1 view $Q" "权威 QuestsViewed.$Q=$srv；$($r.rows -join ' ')；访客1 $g1；访客2 $g2；$($r9[1])" $ok

    Note "## Q2 seat 2 views $Q on its own Fated List (retail screen -> hub claim quest:$Q)"
    QuestPre $false
    $b = Baseline
    $cl0 = ServerLine 'hubClaim '
    $o = Trio @('hub', 'quest', '2', 'open')
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $v = Trio @('hub', 'quest', '2', 'view', $Q) -Soft; if ($v) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $until = [DateTime]::UtcNow.AddSeconds(30)
    do { $cl = ServerLine 'hubClaim '; if ((Num (Field $cl 'served')) -gt (Num (Field $cl0 'served'))) { break }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    $srv = (Read-State @("GameState.QuestsViewed.$Q"))["GameState.QuestsViewed.$Q"]
    $g1 = WaitHub 1 "QuestsViewed.$Q" 'value=true'
    $gq = GuestLine 2 'gateQuest '
    $null = Trio @('hub', 'quest', '2', 'close') -Soft
    $r9 = Rule9 $b 'Q2'
    $ok = @((Check ($srv -ceq 'true') "Q2 server QuestsViewed.$Q=$srv"),
        (Check ($cl -cmatch "last=2:quest:$($Q):\d+:ok") "Q2 the authority served seat 2's claim ($cl)"),
        (Check ((Num (Field $gq 'view')) -ge 1) "Q2 guest 2's gate sent the view claim ($gq)"),
        (Check ($g1 -cmatch 'value=true') "Q2 guest 1's world holds the view ($g1)"), $r9[0]) -notcontains $false
    Row 'Q2 命运之书查看（访客本地界面）' "同 Q1 前态" "访客2 本地命运之书：原版 OpenQuestLogScreen → MouseOverQuest($Q)（trio hub quest 2 open / view）→ 门禁转申请 quest:$Q" "权威 QuestsViewed.$Q=$srv；$cl；访客2 $gq；访客1 $g1；$($r9[1])" $ok

    Note "## Q3 seat 2 cashes out $Q (CLI): status once, GiftPoints +1 for every online seat (D060-2)"
    QuestPre $true
    $b = Baseline
    $w0 = "$(SeatValue 1 'GameState.Resources.GiftPoints')/$(SeatValue 2 'GameState.Resources.GiftPoints')"
    $r = Trio @('questlog', '2', 'cashout', $Q)
    $s1, $s2 = (SeatValue 1 'GameState.Resources.GiftPoints'), (SeatValue 2 'GameState.Resources.GiftPoints')
    $st = (Read-State @("GameState.QuestStatus.$Q"))["GameState.QuestStatus.$Q"]
    $g1 = WaitHub 1 'Resources.GiftPoints' 'value=1\b'; $g2 = WaitHub 2 'Resources.GiftPoints' 'value=1\b'
    $gs1 = WaitHub 1 "QuestStatus.$Q" 'value=CashedOut'; $gs2 = WaitHub 2 "QuestStatus.$Q" 'value=CashedOut'
    $r9 = Rule9 $b 'Q3'
    $ok = @((Check ($st -ceq 'CashedOut') "Q3 server QuestStatus.$Q=$st"),
        (Check ((Num $s1) -eq 1 -and (Num $s2) -eq 1) "Q3 server wallets GiftPoints $w0 -> $s1/$s2"),
        (Check ("$($r.rows)" -cmatch 'rewarded=1,2') "Q3 rewarded both online seats ($($r.rows))"),
        (Check ($g1 -cmatch 'value=1\b' -and $g2 -cmatch 'value=1\b') "Q3 each window's own wallet ($g1; $g2)"),
        (Check ($gs1 -cmatch 'CashedOut' -and $gs2 -cmatch 'CashedOut') "Q3 each window's world status ($gs1; $gs2)"), $r9[0]) -notcontains $false
    Row 'Q3 命运之书领奖（CLI）' "$Q 已完成未领（MorosFirstMeeting），两席 GiftPoints $w0" "trio questlog 2 cashout $Q" "权威 QuestStatus=$st、GiftPoints 席1 $s1 席2 $s2；$($r.rows -join ' ')；访客 $g1 / $g2；$gs1 / $gs2；$($r9[1])" $ok

    Note "## Q4 seat 1 presses cash out on its own Fated List after Q3: refused (one cash out, one reward per seat)"
    $b = Baseline
    $cl0 = ServerLine 'hubClaim '
    $null = Trio @('hub', 'quest', '1', 'open')
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do { $v = Trio @('hub', 'quest', '1', 'view', $Q) -Soft; if ($v) { break }; Start-Sleep -Milliseconds 300 } while ([DateTime]::UtcNow -lt $until)
    $c = Trio @('hub', 'quest', '1', 'cashout', $Q) -Soft
    $gq = GuestLine 1 'gateQuest '
    $cl = ServerLine 'hubClaim '
    $null = Trio @('hub', 'quest', '1', 'close') -Soft
    $s1, $s2 = (SeatValue 1 'GameState.Resources.GiftPoints'), (SeatValue 2 'GameState.Resources.GiftPoints')
    $r9 = Rule9 $b 'Q4'
    $ok = @((Check ((Num $s1) -eq 1 -and (Num $s2) -eq 1) "Q4 no second reward (GiftPoints $s1/$s2)"),
        (Check ((Num (Field $gq 'cashout')) -eq 0) "Q4 guest 1's retail saw CashedOut and sent no claim ($gq)"), $r9[0]) -notcontains $false
    Row 'Q4 命运之书重复领奖' "Q3 后态（已领）" "访客1 本地命运之书按领奖（trio hub quest 1 cashout $Q）" "席1/席2 GiftPoints $s1/$s2；访客1 $gq；$cl；$($r9[1])" $ok
}

# ---- flashback: the remembrance (M0 9.4; D061-8) ----------------------------------------------
Section 'flashback' {
    Note "## F1 seat 2 started the remembrance: entering I_ChronosFlashback01 dresses seat 2 as Chronos, seat 1 hidden and held"
    $null = Trio @('story', 'initiator', '2')
    $null = Trio @('reset', 'new', 'I_ChronosFlashback01', '--preset', 'P2')
    $null = Trio @('wait', 'guests=I_ChronosFlashback01', '--timeout', '90')
    $b = Baseline
    $w = Trio @('wait', 'flashback=on', '--timeout', '60') -Soft
    Snap 'F1'
    $rows = StoryRows
    $f1, $f2 = (GuestLine 1 'storyFlashback '), (GuestLine 2 'storyFlashback ')
    $r9 = Rule9 $b 'F1'
    $ok = @((Check ([bool]$w) "F1 flashback=on on every end ($($w.value))"),
        (Check ($rows -cmatch 'flashback state=on by=2 why=initiator' -and $rows -cmatch 'hidden=1\b') "F1 server: seat 2 plays, seat 1 hidden"),
        (Check ($rows -cmatch 'flashbackSeat seat=2 role=actor \S+ chronosLook=true' -and $rows -cmatch 'flashbackSeat seat=1 role=hidden \S+ chronosLook=false [^|]*blk=[^ ]*flashback') "F1 server heroes: seat 2 Chronos look, seat 1 held (blk flashback)"),
        (Check ($f2 -cmatch 'own=form' -and $f1 -cmatch 'own=hidden' -and $f1 -cmatch 'puppets=2:form') "F1 windows: guest 2 wears the form, guest 1 hidden and draws seat 2 as Chronos ($f1; $f2)"),
        (Check ($r9[1] -notmatch '\+[1-9]') "F1 viewGuard +0")) -notcontains $false
    Row 'F1 9.4 回忆房进入' "trio story initiator 2（席2 的对话建了回忆房）" "trio reset new I_ChronosFlashback01 --preset P2（原版入口 SetupFlashback03）" "$rows；访客1 $f1；访客2 $f2；$($r9[1])" $ok

    Note "## F2 Chronos (seat 2) finds young Melinoe: MelinoeHideAndSeek01 -> MelBackToBedroomPresentation; every seat itself again"
    $b = Baseline
    $null = Trio @('npc', 'queue', 'NPC_Melinoe_Story_01', 'MelinoeHideAndSeek01', '2') -Soft
    $null = Trio @('teleport', '2', 'near', 'NPC_Melinoe_Story_01') -Soft
    $u = Trio @('talk', '2', 'use', 'NPC_Melinoe_Story_01') -Soft
    $until = [DateTime]::UtcNow.AddSeconds(240)
    $done = $null
    do {
        $done = Trio @('wait', 'flashback=none', '--timeout', '3') -Soft
        if ($done) { break }
        if (Trio @('wait', 'talk=advance', '--timeout', '1') -Soft) { $null = Trio @('talk', '2', 'advance') -Soft }
    } while ([DateTime]::UtcNow -lt $until)
    Snap 'F2'
    $rows = StoryRows
    $f1, $f2 = (GuestLine 1 'storyFlashback '), (GuestLine 2 'storyFlashback ')
    $r9 = Rule9 $b 'F2'
    $ok = @((Check ([bool]$done) "F2 flashback=none on every end ($(if ($done) { $done.value }))"),
        (Check ($rows -cmatch 'flashbackLast n=\d+ by=2 why=initiator ended=back hidden=1 shown=1') "F2 server: ended by retail, seat 1 shown again"),
        (Check ($rows -cmatch 'flashbackSeat seat=2 role=self \S+ chronosLook=false' -and $rows -notmatch 'blk=[^ ]*flashback') "F2 server heroes: seat 2 Melinoe again, nobody held"),
        (Check ($f1 -cmatch 'own=self' -and $f2 -cmatch 'own=self' -and $f1 -cmatch 'puppets=-') "F2 windows: both heroes themselves ($f1; $f2)"), $r9[0]) -notcontains $false
    Row 'F2 9.4 回忆结束' "F1 后态；npc queue NPC_Melinoe_Story_01 MelinoeHideAndSeek01 2；席2 传送到小墨利诺厄旁" "trio talk 2 use NPC_Melinoe_Story_01，推进到底（$($u.header)）" "$rows；访客1 $f1；访客2 $f2；$($r9[1])" $ok
}

# ---- credits: the end credits (M0 10.1-10.2; D078) ---------------------------------------------
Section 'credits' {
    Note "## C1 (10.1) EndCredits01: the finale TrueEndingFinale01 advanced; the scroll on every window"
    $null = Trio @('reset', 'new', 'EndCredits01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
    $null = Trio @('wait', 'guests=EndCredits01', '--timeout', '90')
    $b = Baseline
    $until = [DateTime]::UtcNow.AddSeconds(240)
    $scroll = $null
    do {
        $scroll = Trio @('wait', 'credits=scroll', '--timeout', '3') -Soft
        if ($scroll) { break }
        if (Trio @('wait', 'talk=advance', '--timeout', '1') -Soft) { foreach ($s in 1, 2) { $null = Trio @('talk', "$s", 'advance') -Soft } }
    } while ([DateTime]::UtcNow -lt $until)
    Snap 'C1'
    $rows = StoryRows
    $c1, $c2 = (GuestLine 1 'storyCredits '), (GuestLine 2 'storyCredits ')
    $fin = (Read-State @('GameState.TextLinesRecord.TrueEndingFinale01'))['GameState.TextLinesRecord.TrueEndingFinale01']
    $r9 = Rule9 $b 'C1'
    $ok = @((Check ([bool]$scroll) "C1 credits=scroll on every end ($(if ($scroll) { $scroll.value }))"),
        (Check ($fin -ceq 'true') "C1 TrueEndingFinale01 recorded ($fin)"),
        (Check ($rows -cmatch 'credits n=\d+ ph=scroll current=true hidden=1,2') "C1 server: scrolling, both heroes hidden"),
        (Check ($c1 -cmatch 'local=scrolling' -and $c2 -cmatch 'local=scrolling' -and $c1 -cmatch 'ownHidden=true' -and $c2 -cmatch 'ownHidden=true') "C1 windows scroll with their heroes hidden ($c1; $c2)"),
        (Check ($r9[1] -notmatch '\+[1-9]') "C1 viewGuard +0")) -notcontains $false
    Row 'C1 10.1 片尾开始' "trio reset new EndCredits01 --preset P2 --set HecateHideAndSeekIntro01=true（真结局前早已说过的第一次回忆引子）" "进房（Story_EndCredits）→ 推进 TrueEndingFinale01（trio talk advance）" "$rows；TrueEndingFinale01=$fin；访客1 $c1；访客2 $c2；$($r9[1])" $ok

    Note "## C2 (10.2) the scroll and the song run out: the true ending, Kill -> the Crossroads (SongDuration 306 s, the scroll's schedule)"
    $b = Baseline
    $done = Trio @('wait', 'credits=done', '--timeout', '1200') -Soft
    $rowsDone = StoryRows
    $hub = Trio @('wait', 'map=Hub_Main', '--timeout', '120') -Soft
    $gh = Trio @('wait', 'guests=Hub_Main', '--timeout', '120') -Soft
    Snap 'C2'
    $v = Read-State @('CurrentRun.PlayedTrueEnding', 'GameState.ReachedTrueEnding', 'GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01', 'map')
    # this room's own credits record on each window: the current one, or the last one once the window left
    # the room (a window in the Crossroads' local mode may still hold it as current; live C2 run 3 read a stale last)
    $inst = Field $c1 'inst'
    function ThisCredits([int]$Seat) {
        foreach ($p in 'storyCredits ', 'storyCreditsLast ') { $l = GuestLine $Seat $p; if ((Field $l 'inst') -ceq $inst) { return $l } }
        return "no record of inst=$inst"
    }
    $l1, $l2 = (ThisCredits 1), (ThisCredits 2)
    $crow = ($rowsDone -replace '.*?(credits n=)', '$1')
    $sec = Num (Field ($rowsDone -replace '.*?(credits n=)', '$1') 'scrollSeconds'); $exp = Num (Field ($rowsDone -replace '.*?(credits n=)', '$1') 'expected')
    $ok = @((Check ([bool]$done) "C2 credits=done on every end ($(if ($done) { $done.value }))"),
        (Check ($v['CurrentRun.PlayedTrueEnding'] -ceq 'true' -and $v['GameState.ReachedTrueEnding'] -ceq 'true' -and $v['GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01'] -ceq 'true') "C2 true ending records"),
        (Check ((Num (Field $crow 'spawned')) -eq (Num (Field $crow 'of')) -and [math]::Abs($sec - $exp) -le (Num (Field $crow 'of')) / 30.0) "C2 D078: every entry spawned on the schedule's game time; the scroll $sec s vs the schedule $exp s within one frame per wait ($(Num (Field $crow 'of')) waits)"),
        (Check ([bool]$hub -and [bool]$gh) "C2 the server and both guests in Hub_Main ($($v.map); $(if ($gh) { $gh.value }))"),
        (Check ($l1 -cmatch 'local=ended' -and $l2 -cmatch 'local=ended' -and $l1 -cmatch 'spawned=(\d+) of=\1\b' -and $l2 -cmatch 'spawned=(\d+) of=\1\b') "C2 both windows' scroll of this room (inst=$inst) ran to its end ($l1; $l2)")) -notcontains $false
    Row 'C2 10.2 片尾结束' "C1 后态（滚动中）" "等原版 CreditsScrollEnded 与歌曲（trio wait credits=done，超时 1200 s，权威的游戏时间在滚动中约为墙钟的 0.58 倍）" "$rowsDone；PlayedTrueEnding=$($v['CurrentRun.PlayedTrueEnding']) ReachedTrueEnding=$($v['GameState.ReachedTrueEnding']) 雕像=$($v['GameState.WorldUpgrades.Cosmetic_SunMoonTimeSculpture01'])；map=$($v.map)；访客1 $l1；访客2 $l2" $ok
}

# ---- creditsprobe: the authority's scroll progress against game time and wall time (diagnosis) ----
Section 'creditsprobe' {
    $null = Trio @('reset', 'new', 'EndCredits01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
    $null = Trio @('wait', 'guests=EndCredits01', '--timeout', '90')
    $until = [DateTime]::UtcNow.AddSeconds(240)
    do {
        if (Trio @('wait', 'credits=scroll', '--timeout', '3') -Soft) { break }
        if (Trio @('wait', 'talk=advance', '--timeout', '1') -Soft) { foreach ($s in 1, 2) { $null = Trio @('talk', "$s", 'advance') -Soft } }
    } while ([DateTime]::UtcNow -lt $until)
    for ($i = 0; $i -lt 8; $i++) {
        $row = ServerLine 'credits n='
        $c1 = GuestLine 1 'storyCredits '
        Note "probe $i wall=$([DateTime]::UtcNow.ToString('HH:mm:ss')) server: $row | guest1: $c1"
        Start-Sleep -Seconds 15
    }
}

Save-Rows
Note "`nfailures: $($script:failures.Count) $($script:failures -join '; ')"
if ($script:failures.Count) { exit 1 }
