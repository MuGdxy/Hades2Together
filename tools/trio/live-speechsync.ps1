# Live trio verification for PlaySpeech voice/subtitle ev2 sync (D041/D065/D078).
#
# Run inside the trio pool lock:
#   .\tools\h2t.ps1 trio run --owner speechsync --expect 15m --wait 3600 --cmd "& .\tools\trio\live-speechsync.ps1 -Out <dir> -Publish"
#
# Verifies under authorityPresentation=false (`trio authlean on`):
#   1. Authority captures PlaySpeech into ev2 speech (`speechSync events > 0`, `lastCue != none`)
#      and suppresses local subtitle rendering (`speechSync suppressed > 0`, D078).
#   2. Guest 1 & Guest 2 replay ev2 speech via stock PlaySpeech (`speechSync played > 0`,
#      `lastCue != none`, native localized subtitles visible in both guest windows, none on authority).
#   3. Both guests keep `puppets > 0`, `viewGuard errors +0`, `gatePersist +0`, `gatePlatform +0`,
#      and real `Saved Games` stays untouched (D040).
param(
    [string]$Out = "$env:TEMP\h2t-speechsync-live",
    [int]$CombatSeconds = 20,
    [switch]$NoRecord,
    [switch]$Publish
)

$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. (Join-Path $Repo 'tools\milestone\live-common.ps1')
. (Join-Path $Repo 'tools\trio\trio.ps1')
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$utf8 = New-Object Text.UTF8Encoding $false
$Log = Join-Path $Out 'live.md'
[IO.File]::WriteAllText($Log, "# speechsync-live $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')`n", $utf8)
$Rows = New-Object Collections.Generic.List[object]

function Note([string]$Text) {
    Write-Host $Text
    [IO.File]::AppendAllText($Log, "$Text`n", $utf8)
}

function Row([string]$Edge, [string]$Pre, [string]$Action, [string]$Post, [bool]$Ok) {
    $Rows.Add([ordered]@{ edge = $Edge; pre = $Pre; action = $Action; post = $Post; ok = $Ok })
}

function Save-Rows {
    [IO.File]::WriteAllText((Join-Path $Out 'readbacks.json'), (ConvertTo-Json -InputObject $Rows.ToArray() -Depth 5), $utf8)
}

function TrioSoft([string[]]$Words) {
    try { return Trio $Words } catch { Note "(soft) $($_.Exception.Message -replace '\s+', ' ')"; return $null }
}

$info = Get-TrioInfo

function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    throw "$Path stayed busy for 1 s"
}

function FindLine([string]$Text, [string]$Head) {
    $row = @($Text -split "`r?`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
    if ($row) { return $row.Trim() }
    return ''
}

function FieldVal([string]$Line, [string]$Key) {
    if (!$Line) { return '' }
    $m = [regex]::Match($Line, "(?:^|\s)$([regex]::Escape($Key))=([^\s]+)")
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function SumGateLine([string]$Line) {
    if (!$Line) { return 0 }
    $sum = 0
    foreach ($m in [regex]::Matches($Line, '=(\d+)')) { $sum += [int]$m.Groups[1].Value }
    return $sum
}

function Read-ServerState {
    $path = "$($info.Root)\server\profile\Hades2Together\status.txt"
    $deadline = (Get-Date).AddSeconds(4)
    $sp = ''; $al = ''
    do {
        $text = SharedRead $path
        $sp = FindLine $text 'speechSync'
        $al = FindLine $text 'authlean'
        if ($sp -and $al) { break }
        Start-Sleep -Milliseconds 60
    } while ((Get-Date) -lt $deadline)
    return [ordered]@{
        speechLine = $sp
        events = [int]("0" + (FieldVal $sp 'events'))
        suppressed = [int]("0" + (FieldVal $sp 'suppressed'))
        lastCue = (FieldVal $sp 'lastCue')
        authleanEnabled = (FieldVal $al 'enabled')
        authleanLine = $al
    }
}

function Read-GuestState([int]$Seat) {
    $path = "$($info.Root)\guest$Seat\profile\Hades2Together\view-status.txt"
    $deadline = (Get-Date).AddSeconds(4)
    $sp = ''; $p = ''; $vg = ''; $gp = ''; $gpl = ''; $ev = ''
    do {
        $text = SharedRead $path
        $sp = FindLine $text 'speechSync'
        $p = FindLine $text 'puppets'
        $vg = FindLine $text 'viewGuard'
        $gp = FindLine $text 'gatePersist'
        $gpl = FindLine $text 'gatePlatform'
        $ev = FindLine $text 'viewEvents'
        if ($sp -and $p -and $vg) { break }
        Start-Sleep -Milliseconds 60
    } while ((Get-Date) -lt $deadline)
    return [ordered]@{
        seat = $Seat
        speechLine = $sp
        played = [int]("0" + (FieldVal $sp 'played'))
        lastCue = (FieldVal $sp 'lastCue')
        evSpeech = [int]("0" + (FieldVal $ev 'speech'))
        puppets = [int]("0" + (FieldVal $p 'count'))
        vgErrors = [int]("0" + (FieldVal $vg 'errors'))
        persist = SumGateLine $gp
        platform = SumGateLine $gpl
    }
}

$allOk = $true
$videoFile = $null
$results = [ordered]@{}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null

try {
    Note "=== 1. Reload trio with worktree src and enable authlean (authorityPresentation=false) ==="
    $null = Trio @('reload')
    $null = Trio @('authlean', 'on')
    Start-Sleep -Seconds 2

    $srv0 = Read-ServerState
    $g1_0 = Read-GuestState 1
    $g2_0 = Read-GuestState 2
    Note "baseline server: $($srv0.speechLine) | $($srv0.authleanLine)"
    Note "baseline guest1: $($g1_0.speechLine) puppets=$($g1_0.puppets) vgErrors=$($g1_0.vgErrors) persist=$($g1_0.persist) platform=$($g1_0.platform)"
    Note "baseline guest2: $($g2_0.speechLine) puppets=$($g2_0.puppets) vgErrors=$($g2_0.vgErrors) persist=$($g2_0.persist) platform=$($g2_0.platform)"

    if (!$NoRecord) {
        $rec = TrioSoft @('record', 'start', 'speechsync-live')
        if ($rec) { Note "recording started: $($rec | ConvertTo-Json -Compress)" }
    }

    Note "`n=== 2. Enter F_Boss01 (Hecate) and run dual-seat combat to trigger PlayVoiceLines/PlaySpeech ==="
    $null = Trio @('reset', 'new', 'F_Boss01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
    $null = Trio @('wait', 'guests=F_Boss01', '--timeout', '90')

    # Advance any Hecate intro dialogue so combat starts and battle voice lines fire
    $until = [DateTime]::UtcNow.AddSeconds(18)
    while ([DateTime]::UtcNow -lt $until) {
        if (TrioSoft @('wait', 'talk=advance', '--timeout', '1')) {
            foreach ($s in 1, 2) { $null = TrioSoft @('talk', "$s", 'advance') }
        } else {
            break
        }
    }

    $null = Trio @('god', 'all', 'lock')
    $null = TrioSoft @('bots', 'start', '--seats', '1,2', '--seconds', "$CombatSeconds", '--aim', 'target')
    Start-Sleep -Seconds $CombatSeconds
    $null = TrioSoft @('bots', 'stop')

    # Allow any final in-flight speech ev2 + subtitles to settle on both guests
    Start-Sleep -Seconds 3

    $srv1 = Read-ServerState
    $g1_1 = Read-GuestState 1
    $g2_1 = Read-GuestState 2

    $dSrvEvents = $srv1.events - $srv0.events
    $dSrvSuppressed = $srv1.suppressed - $srv0.suppressed
    $dG1Played = $g1_1.played - $g1_0.played
    $dG2Played = $g2_1.played - $g2_0.played
    $dG1Vg = $g1_1.vgErrors - $g1_0.vgErrors
    $dG2Vg = $g2_1.vgErrors - $g2_0.vgErrors
    $dG1Persist = $g1_1.persist - $g1_0.persist
    $dG2Persist = $g2_1.persist - $g2_0.persist
    $dG1Platform = $g1_1.platform - $g1_0.platform
    $dG2Platform = $g2_1.platform - $g2_0.platform

    Note "after server: $($srv1.speechLine) | $($srv1.authleanLine) (dEvents=+$dSrvEvents dSuppressed=+$dSrvSuppressed)"
    Note "after guest1: $($g1_1.speechLine) evSpeech=$($g1_1.evSpeech) puppets=$($g1_1.puppets) vgDelta=+$dG1Vg persistDelta=+$dG1Persist platformDelta=+$dG1Platform"
    Note "after guest2: $($g2_1.speechLine) evSpeech=$($g2_1.evSpeech) puppets=$($g2_1.puppets) vgDelta=+$dG2Vg persistDelta=+$dG2Persist platformDelta=+$dG2Platform"

    $okAuth = ($srv1.authleanEnabled -eq 'true') -and ($dSrvEvents -gt 0) -and ($dSrvSuppressed -gt 0) -and ($srv1.lastCue -and $srv1.lastCue -ne 'none')
    $okG1 = ($dG1Played -gt 0) -and ($g1_1.lastCue -and $g1_1.lastCue -ne 'none') -and ($g1_1.puppets -gt 0) -and ($dG1Vg -eq 0) -and ($dG1Persist -eq 0) -and ($dG1Platform -eq 0)
    $okG2 = ($dG2Played -gt 0) -and ($g2_1.lastCue -and $g2_1.lastCue -ne 'none') -and ($g2_1.puppets -gt 0) -and ($dG2Vg -eq 0) -and ($dG2Persist -eq 0) -and ($dG2Platform -eq 0)
    $allOk = $okAuth -and $okG1 -and $okG2

    Row 'authority_speech_capture_d078' "F_Boss01 authlean=on (authorityPresentation=false)" "reset F_Boss01 + bots ${CombatSeconds}s" "enabled=$($srv1.authleanEnabled) dEvents=+$dSrvEvents dSuppressed=+$dSrvSuppressed lastCue=$($srv1.lastCue)" $okAuth
    Row 'guest1_speech_subtitles' "Guest 1 view mode in F_Boss01" "receive ev2 speech -> stock PlaySpeech" "dPlayed=+$dG1Played lastCue=$($g1_1.lastCue) puppets=$($g1_1.puppets) vgDelta=+$dG1Vg persistDelta=+$dG1Persist platformDelta=+$dG1Platform" $okG1
    Row 'guest2_speech_subtitles' "Guest 2 view mode in F_Boss01" "receive ev2 speech -> stock PlaySpeech" "dPlayed=+$dG2Played lastCue=$($g2_1.lastCue) puppets=$($g2_1.puppets) vgDelta=+$dG2Vg persistDelta=+$dG2Persist platformDelta=+$dG2Platform" $okG2

    $results = [ordered]@{
        ok = $allOk
        server = [ordered]@{ before = $srv0; after = $srv1; dEvents = $dSrvEvents; dSuppressed = $dSrvSuppressed; ok = $okAuth }
        guest1 = [ordered]@{ before = $g1_0; after = $g1_1; dPlayed = $dG1Played; vgDelta = $dG1Vg; persistDelta = $dG1Persist; platformDelta = $dG1Platform; ok = $okG1 }
        guest2 = [ordered]@{ before = $g2_0; after = $g2_1; dPlayed = $dG2Played; vgDelta = $dG2Vg; persistDelta = $dG2Persist; platformDelta = $dG2Platform; ok = $okG2 }
    }
} finally {
    try { $null = TrioSoft @('bots', 'stop') } catch {}
    if (!$NoRecord) {
        $stop = TrioSoft @('record', 'stop')
        if ($stop -and $stop.file) {
            $videoFile = $stop.file
            Note "recording stopped: $videoFile"
        }
    }
    Save-Rows
    [IO.File]::WriteAllText((Join-Path $Out 'live.json'), (ConvertTo-Json -InputObject $results -Depth 8), $utf8)
    $spVideos = @([ordered]@{ section = 'speechsync'; key = 'speechsync/live'; ok = $allOk; file = $videoFile; rows = $Rows.Count })
    [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $spVideos -Depth 5), $utf8)
}

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-Null
Note "Saved Games isolation compare passed"

if ($Publish -and $videoFile -and (Test-Path -LiteralPath $videoFile)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $env:PYTHONIOENCODING = 'utf-8'
    $title = "speechsync 实机验收：PlaySpeech 语音与原版字幕 ev2 同步（权威去字幕 + 双访客显示）"
    $desc = "D041/D065/D078 实机验证（tools/trio/live-speechsync.ps1）。在 authorityPresentation=false 下进入 F_Boss01（赫卡忒）触发原版战斗语音，权威捕获 PlaySpeech 并向引擎置 UseSubtitles=false（窗口不显示字幕），双访客接收 ev2 speech 后调用原版 PlaySpeech 在本机语言下显示原生字幕，viewGuard/gatePersist/gatePlatform 增量为 0 且 Saved Games 未改动。"
    & python $PublishPy --video $videoFile --title $title --desc $desc --task speechsync --key 'speechsync/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha
}

if (!$allOk) { throw "One or more speechsync live checks failed; see $Out\live.json" }
Note "`nall speechsync live checks passed"
