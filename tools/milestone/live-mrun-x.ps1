# M0 多人专属边实机验收：T10 X1-X5 (D059, D026, D039, D047-2, D057-1, D086-D088)
# 覆盖：
#   X1 一席倒地时换房 → 新房 1 HP 复活（D026）
#   X2 投票中掉线 → 该席表态清除、不再阻塞（D039）
#   X3 对白选项分票 → 平票取发起者（D057-1）
#   X4 中途加入与缩放 → 战斗锁人数、一夜新身份排队、回营入座并复制在线席个人状态（D086/D087/D088）
#   X5 首席倒地时的代表席 → 代表席转给最小存活席，接管房间事件对白与行动（D047-2）
# 用法（须在 trio 锁内运行）：
#   .\tools\h2t.ps1 trio run --owner mrun-a --expect 25m --wait 3600 --cmd "& .\tools\milestone\live-mrun-x.ps1 -Out <dir> [-Publish]"
param(
    [string]$Out = "$env:TEMP\h2t-mrun-x",
    [string[]]$Only = @('X1', 'X2', 'X3', 'X4', 'X5'),
    [switch]$Publish,
    [switch]$NoRecord
)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"

if ($Only.Count -eq 1 -and $Only[0] -match ',') { $Only = $Only[0] -split ',' }
$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$package = Join-Path $store 'package'
$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$inv = [Globalization.CultureInfo]::InvariantCulture

function Read-Shared([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return '' }
    $until = [DateTime]::UtcNow.AddSeconds(3)
    while ($true) {
        try {
            $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return ((New-Object IO.StreamReader($stream)).ReadToEnd()).Trim() } finally { $stream.Dispose() }
        } catch {
            if ([DateTime]::UtcNow -ge $until) { return '' }
            Start-Sleep -Milliseconds 50
        }
    }
}
function ProfileFile([string]$Instance, [string]$Name) { return Read-Shared "$package\$Instance\profile\Hades2Together\$Name" }
function StatusLine([string]$Instance, [string]$File, [string]$Prefix, [int]$Seconds = 5) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $line = @((ProfileFile $Instance $File) -split "`r?`n" | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0]
        if ($line) { return $line.Trim() }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $until)
    return ''
}
function ServerLine([string]$Word) { return StatusLine 'server' 'status.txt' "$Word " }
function Field([string]$Line, [string]$Name) { if ($Line -and $Line -cmatch "(?:\A| )$Name=(\S+)") { return $Matches[1] }; return $null }
function Num([object]$v) { if ("$v" -match '\A-?[0-9.]+\z') { return [double]::Parse("$v", $inv) }; return 0 }
function Rows($Reply) { return @($Reply.rows) + @($Reply.reply) | Where-Object { $_ } }
function Until([scriptblock]$Probe, [double]$Seconds = 30) {
    $until = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { if (& $Probe) { return $true }; Start-Sleep -Milliseconds 200 } while ([DateTime]::UtcNow -lt $until)
    return [bool](& $Probe)
}

function GuestViewInfo([int]$Seat) {
    $text = ProfileFile "guest$Seat" 'view-status.txt'
    $lines = @($text -split "`r?`n")
    function Pick([string]$Prefix) { return @($lines | Where-Object { $_.StartsWith($Prefix, [StringComparison]::Ordinal) })[0] }
    $p = Pick 'puppets count='; $vg = Pick 'viewGuard '; $hl = Pick 'hubLocal '
    return [ordered]@{ puppets = [int](Num (Field $p 'count')); errors = [int](Num (Field $vg 'errors')); hubMode = Field $hl 'mode'; localHub = Field $hl 'localHub' }
}
function Baseline {
    $g1, $g2 = (GuestViewInfo 1), (GuestViewInfo 2)
    return @{ vg1 = $g1.errors; vg2 = $g2.errors }
}
function CheckRule9([hashtable]$Base, [string]$Tag, [int[]]$Seats = @(1, 2), [switch]$HubMode) {
    $parts = @(); $allOk = $true
    foreach ($s in $Seats) {
        if (!$HubMode) { $null = Until { (GuestViewInfo $s).puppets -gt 0 } 10 }
        $gv = GuestViewInfo $s
        $d = $gv.errors - $Base["vg$s"]
        if ($HubMode) {
            $ok = (Check ($gv.hubMode -ceq 'local' -and $d -le 0) "$Tag G$s local=$($gv.localHub) vg+$d")
            $parts += "G$s=$($gv.hubMode):$($gv.localHub):vg+$d"
        } else {
            $ok = (Check ($gv.puppets -gt 0 -and $d -le 0) "$Tag G$s puppets=$($gv.puppets) vg+$d")
            $parts += "G$s=$($gv.puppets)/vg+$d"
        }
        $allOk = $allOk -and $ok
    }
    return @($allOk, ($parts -join ', '))
}

function HeroRow([int]$Seat) {
    $rows = Rows (Trio @('seatctx', 'integrity'))
    if ($Seat -eq 1) { return @($rows | Where-Object { $_ -cmatch '\Astock seat1 ' })[0] }
    return @($rows | Where-Object { $_ -cmatch "\Aseat$Seat " })[0]
}
function HpText([int]$Seat) { return Field (HeroRow $Seat) 'hp' }

function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=\S+ walletDigest=\S+ (.*)\z') {
            $seat = [int]$Matches[1]
            $tail = $Matches[3]
            $w = @{ id = $Matches[2]; text = $tail }
            foreach ($pair in ($tail -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[$seat] = $w
        } elseif ($row -cmatch '\AseatPersonal ') { $out.line = $row }
    }
    return $out
}

function Claim-FirstBoon {
    $id = (Trio @('wait', 'reward', '--timeout', '30')).value
    $null = Trio @('reward', 'take', '1', "$id")
    $null = Trio @('wait', 'menu', '1', '--timeout', '10')
    $opt = @((Rows (Trio @('reward', 'list', '1'))) | ForEach-Object { if ($_ -cmatch '\Aoption name=(\w+)') { $Matches[1] } })[0]
    $null = Trio @('reward', 'choose', '1', $opt)
    $null = Trio @('wait', 'door=unlocked', '--timeout', '20')
}

$serverConfig = Read-Shared "$package\server\Ship\ReturnOfModding\plugins\MuGdxy-Hades2Together\config.lua"
$playerPort = if ($serverConfig -cmatch '(?m)^config\.playerPort = (\d+)') { [int]$Matches[1] } else { 27780 }
$texlua = (Get-Command texlua.exe -CommandType Application -ErrorAction SilentlyContinue).Source
$luaArgs = @()
if (!$texlua) { $texlua = 'C:\Users\81946\AppData\Local\Programs\MiKTeX\miktex\bin\x64\luatex.exe'; $luaArgs = @('--luaonly') }

$ncStatus = Join-Path $Out 'newcomer.txt'; $ncStop = Join-Path $Out 'newcomer.stop'
$script:ncProc = $null
$script:leftSeat2 = $false
$script:voteChanged = $false
$script:videoFile = $null

& python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$recStarted = $false
if (!$NoRecord) {
    $r = Trio @('record', 'start', 'mrun-x') -Soft
    if ($r) { $recStarted = $true }
}

try {
    # =========================================================================
    # X1 一席倒地时换房 -> 1 HP 复活 (D026)
    # =========================================================================
    if ($Only -contains 'X1') {
        Note "`n## X1 down seat room transition -> 1 HP revive"
        $null = Trio @('godkeep', 'off'); $null = Trio @('god', 'all', 'lock')
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('state', 'set', 'CurrentRun.CurrentRoom.ChosenRewardType=Boon', 'CurrentRun.CurrentRoom.ForceLootName=ApolloUpgrade')
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        Claim-FirstBoon
        $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
        $null = Until { (ServerLine 'down') -cmatch '2:down' } 15
        $hp0 = HpText 2
        $b = Baseline
        $null = Trio @('god', 'all', 'on')
        $start = Trio @('exit', '1', 'start')
        $null = Trio @('exit', '2', 'confirm') -Soft
        $at = if ([string]$start.reply -cmatch ' at=([0-9.]+)') { $Matches[1] } else { '' }
        $null = Trio @('wait', 'exit=go', '--after', $at, '--timeout', '15')
        $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.Name', '!=', 'F_Combat02', '--timeout', '60')
        $nextMap = (Read-State @('map')).map
        $null = Trio @('wait', "guests=$nextMap", '--timeout', '60')
        $null = Until { (HpText 2) -cmatch '\A1(\.0)?/' } 20
        $hp1 = HpText 2
        $r9 = CheckRule9 $b 'X1'
        $ok = @((Check ($hp0 -cmatch '\A0(\.0)?/') "X1 pre seat 2 down hp=$hp0"),
            (Check ($hp1 -cmatch '\A1(\.0)?/') "X1 post seat 2 revived hp=$hp1 in $nextMap"),
            $r9[0]) -notcontains $false
        Row 'X1' "F_Combat02 出口解锁，席2 倒地 hp=$hp0" '出门投票进下一房（D039 + D026）' "新房=$nextMap 席2 hp=$hp1; $($r9[1])" $ok
    }

    # =========================================================================
    # X2 投票中掉线 -> 该席表态清除、不再阻塞 (D039/D080)
    # =========================================================================
    if ($Only -contains 'X2') {
        Note "`n## X2 disconnect during exit vote"
        $null = Trio @('config', 'set', 'exitVoteSeconds', '30')
        $script:voteChanged = $true
        $null = Trio @('godkeep', 'on'); $null = Trio @('god', 'all', 'lock')
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('state', 'set', 'CurrentRun.CurrentRoom.ChosenRewardType=Boon', 'CurrentRun.CurrentRoom.ForceLootName=ApolloUpgrade')
        $null = Trio @('met', 'ApolloUpgrade')
        $null = Trio @('env', 'clear')
        Claim-FirstBoon
        $b = Baseline
        $prevId = Field (ServerLine 'exitLast') 'id'
        $start = Trio @('exit', '1', 'start')
        $voting = Until { (ServerLine 'exitVote') -cmatch 'phase=voting' } 10
        $vBefore = ServerLine 'exitVote'
        $null = Trio @('net', '2', 'leave'); $script:leftSeat2 = $true
        $null = Trio @('wait', 'presence', '2', 'offline', '--timeout', '15')
        $decided = Until { (Field (ServerLine 'exitLast') 'id') -cne $prevId } 20
        $last = ServerLine 'exitLast'
        $null = Trio @('wait', 'field', 'CurrentRun.CurrentRoom.Name', '!=', 'F_Combat02', '--timeout', '60')
        $nextMap = (Read-State @('map')).map
        $r9 = CheckRule9 $b 'X2' @(1)
        $null = Trio @('net', '2', 'rejoin'); $script:leftSeat2 = $false
        $null = Trio @('wait', 'presence', '2', 'online', '--timeout', '30')
        if ($Only -notcontains 'X3') {
            $null = Trio @('config', 'set', 'exitVoteSeconds', '1')
            $script:voteChanged = $false
        }
        $ok = @((Check $voting "X2 voting started ($vBefore)"),
            (Check ($decided -and $last -cmatch 'result=go') "X2 seat 2 offline cleared block -> go ($last)"),
            (Check ($nextMap -cne 'F_Combat02') "X2 arrived at $nextMap"),
            $r9[0]) -notcontains $false
        Row 'X2' "F_Combat02 出口解锁（exitVoteSeconds=30），席1 发起投票 ($vBefore)" 'trio net 2 leave（投票中席2 掉线）' "$last; 到达 $nextMap（无须等 30 s）; $($r9[1])" $ok
    }

    # =========================================================================
    # X3 对白选项分票 -> 平票取发起者 (D057-1)
    # =========================================================================
    if ($Only -contains 'X3') {
        Note "`n## X3 dialogue choice split vote -> tie goes to initiator (D057-1)"
        $choiceLine = 'NemesisBecomingCloserGetFreeItem01'
        if (-not $script:voteChanged) {
            $null = Trio @('config', 'set', 'exitVoteSeconds', '20')
            $script:voteChanged = $true
        }
        $null = Trio @('godkeep', 'on'); $null = Trio @('god', 'all', 'lock')
        $null = Trio @('reset', 'new', 'F_Story01', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_Story01', '--timeout', '60')
        $null = Trio @('state', 'set', '--seat', '1', 'GameState.TextLinesChoiceRecord.NemesisPostCombatBecomingCloser01=Choice_NemesisAccept')
        $sp = Trio @('npc', 'spawn', 'NPC_Nemesis_01', '1', 'NemesisRandomEvent')
        $npcId = if ($sp.header -cmatch ' id=(\d+)') { $Matches[1] } else { throw "spawn failed: $($sp.header)" }
        $null = Trio @('npc', 'queue', $npcId, $choiceLine, '1')
        $null = Trio @('talk', 'mainline', $choiceLine, 'on')
        $null = Trio @('teleport', '1', 'near', $npcId, '100')
        $null = Trio @('teleport', '2', 'near', $npcId, '100')
        $b = Baseline
        $null = Trio @('talk', '1', 'use', $npcId)
        $null = Trio @('wait', 'talkseat', '1', 'advance', '--timeout', '15')
        $null = Trio @('talk', '1', 'advance')
        $null = Trio @('wait', 'talkseat', '1', 'choice', '--timeout', '15')
        # 分票：发起者席 1 投选项 2，席 2 投选项 1 -> 1:1 平票取发起者（选项 2）
        $null = Trio @('talk', '1', 'vote', '2')
        $vote2 = Trio @('talk', '2', 'vote', '1')
        if (-not ($vote2 -and $vote2.status -ceq 'decided')) {
            $null = Trio @('wait', 'talkseat', '1', 'decided', '--timeout', '30') -Soft
        }
        $null = Trio @('wait', 'talkline', '1', '3', '--timeout', '15') -Soft
        $null = Until { (ServerLine 'talkLastLine') -cmatch 'result=\d+' } 10
        $lastLine = ServerLine 'talkLastLine'
        $null = Until {
            $t = Trio @('talk', 'status') -Soft
            if ($t -and ("$($t.rows -join ' ')" -cmatch 'phase=idle')) { $true }
            else { $null = Trio @('talk', '1', 'advance') -Soft; $false }
        } 45
        $null = Trio @('talk', 'mainline', 'clear') -Soft
        $r9 = CheckRule9 $b 'X3'
        $ok = @((Check ($lastLine -cmatch 'result=2\b' -and $lastLine -cmatch 'reason=tie_talker') "X3 tie went to initiator option 2 ($lastLine)"),
            $r9[0]) -notcontains $false
        Row 'X3' "F_Story01，NemesisRandomEvent 排主线选项句 $choiceLine，发起者=席1" '推进至选项 → 席1 投 2，席2 投 1（1:1 分票）' "$lastLine; $($r9[1])" $ok
    }

    # =========================================================================
    # X4 中途加入与缩放 (D086/D087/D088)
    # =========================================================================
    if ($Only -contains 'X4') {
        Note "`n## X4 mid-run join & enemy scaling (D086/D087/D088)"
        $null = Trio @('godkeep', 'on'); $null = Trio @('god', 'all', 'lock')
        $null = Trio @('reset', 'new', 'F_Combat01', '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateHideAndSeekIntro01=true')
        $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60')
        $b = Baseline
        $sc = Trio @('scale', 'status', '--timeout', '5')
        $elig = @($sc.server.units | Where-Object { $_.eligible -ceq 'true' })
        $scaledOk = $elig.Count -gt 0 -and @($elig | Where-Object { [Math]::Abs((Num $_.k) - 1.5) -gt 0.01 }).Count -eq 0
        # 一夜中新身份加入 -> 排队 (D087)；使用唯一身份名避免复用前次实机已入册的同名席位
        $ncName = "Newcomer$([DateTime]::UtcNow.ToString('HHmmss'))"
        Remove-Item -LiteralPath $ncStatus, $ncStop -ErrorAction SilentlyContinue
        $script:ncProc = Start-Process -FilePath $texlua -ArgumentList ($luaArgs + @("`"$Repo\tools\trio\newcomer.lua`"", $ncName, "$playerPort", "`"$ncStatus`"", "`"$ncStop`"")) -WindowStyle Hidden -PassThru
        $null = Until { (Read-Shared $ncStatus) -cmatch 'state=(queued|joined|error)' } 20
        $ncNight = Read-Shared $ncStatus
        $queuedOk = $ncNight -cmatch 'state=queued' -and $ncNight -cmatch 'reason=night'
        # 回到十字路口 -> 入座并复制一名在线席个人状态 (D087/D088)
        $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '777')
        $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '333')
        $null = Trio @('godkeep', 'off'); $null = Trio @('env', 'clear'); $null = Trio @('wait', 'cleared', '--timeout', '30') -Soft; $null = Trio @('god', 'all', 'off')
        $null = Trio @('hp', '1', '1')
        $null = Until { if ((ServerLine 'down') -cmatch '1:down') { $true } else { $null = Trio @('hurt', '1', '5') -Soft; (ServerLine 'down') -cmatch '1:down' } } 15
        $null = Trio @('hp', '2', '1'); $null = Trio @('hurt', '2', '5')
        $joined = Until {
            if ((Read-Shared $ncStatus) -cmatch 'state=joined') { $true }
            else {
                if ((ServerLine 'talk') -cnotmatch 'phase=idle') { $null = Trio @('talk', '1', 'advance') -Soft }
                $false
            }
        } 90
        $ncHub = Read-Shared $ncStatus
        $seat3 = if ($ncHub -cmatch 'seat=(\d+)') { [int]$Matches[1] } else { 3 }
        $w = Wallets
        $origin = if ($w.line -cmatch "origins=\S*$ncName<(\w+)") { $Matches[1] } else { 'none' }
        $srcSeat = @(1, 2 | Where-Object { $w[$_] -and $w[$_].id -ceq $origin })[0]
        $copied = $srcSeat -and $w[$seat3] -and $w[$seat3].MetaCurrency -eq $w[$srcSeat].MetaCurrency
        # 验证独立复制：改新席不影响来源席
        $null = Trio @('wallet', 'set', "$seat3", 'MetaCurrency', '5')
        $w2 = Wallets
        $indep = $w2[$seat3].MetaCurrency -eq 5 -and $srcSeat -and $w2[$srcSeat].MetaCurrency -eq $w[$srcSeat].MetaCurrency
        [IO.File]::WriteAllText($ncStop, 'stop')
        $null = Trio @('wait', 'presence', "$seat3", 'offline/closed', '--timeout', '15') -Soft
        $null = Until { (GuestViewInfo 1).hubMode -ceq 'local' -and (GuestViewInfo 2).hubMode -ceq 'local' } 120
        $r9 = CheckRule9 $b 'X4' @(1, 2) -HubMode
        $ok = @((Check $scaledOk "X4 2-online scaling k=1.5 ($($elig.Count) units)"),
            (Check $queuedOk "X4 newcomer queued during night ($ncNight)"),
            (Check ($joined -and $copied -and $indep) "X4 seated at Hub seat=$seat3 name=$ncName origin=$origin copied=$copied indep=$indep ($ncHub)"),
            $r9[0]) -notcontains $false
        Row 'X4' "F_Combat01（2 席在线，席1 MetaCurrency=777 席2=333）" "一夜中新身份 $ncName 接入 → 全员回营到十字路口入座并验证独立复制" "2人缩放k=1.5=$scaledOk; 夜排队=$queuedOk; 回营入座 seat=$seat3 来源=$origin 复制=$copied 独立=$indep; $($r9[1])" $ok
    }

    # =========================================================================
    # X5 首席倒地时的代表席接管 (D047-2)
    # =========================================================================
    if ($Only -contains 'X5') {
        Note "`n## X5 seat 1 down -> representative transfers to seat 2 (D047-2)"
        $null = Trio @('godkeep', 'off'); $null = Trio @('god', 'all', 'lock')
        $null = Trio @('reset', 'new', 'F_Combat02', '--preset', 'P2')
        $null = Trio @('wait', 'guests=F_Combat02', '--timeout', '60')
        $null = Trio @('env', 'clear'); $null = Trio @('wait', 'cleared', '--timeout', '30') -Soft; $null = Trio @('god', 'all', 'off')
        $rep0 = Field (ServerLine 'seatContext') 'repSeat'
        $b = Baseline
        $null = Trio @('hp', '1', '1')
        $downOk = Until { if ((ServerLine 'down') -cmatch '1:down') { $true } else { $null = Trio @('hurt', '1', '5') -Soft; (ServerLine 'down') -cmatch '1:down' } } 15
        $repOk = Until { (Field (ServerLine 'seatContext') 'repSeat') -ceq '2' } 10
        $rep1 = Field (ServerLine 'seatContext') 'repSeat'
        # 房间事件对白以代表席（席 2）为主语推进
        $sp = Trio @('npc', 'spawn', 'NPC_Nemesis_01', '2')
        $npcId = if ($sp.header -cmatch ' id=(\d+)') { $Matches[1] } else { throw "spawn failed: $($sp.header)" }
        $null = Trio @('npc', 'play', $npcId, 'NemesisAboutWaiting01')
        $playedAs2 = Until { (ServerLine 'talkCurrent') -cmatch 'seat=2 ' } 15
        $cur = ServerLine 'talkCurrent'
        $null = Until {
            $t = Trio @('talk', 'status') -Soft
            if ($t -and ("$($t.rows -join ' ')" -cmatch 'phase=idle')) { $true }
            else { $null = Trio @('talk', '2', 'advance') -Soft; $false }
        } 45
        $r9 = CheckRule9 $b 'X5'
        $ok = @((Check ($rep0 -ceq '1' -and $downOk -and $repOk -and $rep1 -ceq '2') "X5 repSeat $rep0 -> $rep1"),
            (Check $playedAs2 "X5 room-event dialogue run as rep seat 2 ($cur)"),
            $r9[0]) -notcontains $false
        Row 'X5' "F_Combat02 清场，初始 repSeat=$rep0" '席1 致死倒地（hp 1 1; hurt 1 5）→ 触发房间事件对白 NemesisAboutWaiting01' "repSeat=$rep1，对白主语=$cur，由席2 推进完成; $($r9[1])" $ok
    }
} catch {
    Note "**ERROR** [X]: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
    $script:failures += "X error: $($_.Exception.Message)"
    Row 'X-error' '异常中断' 'X' "$($_.Exception.Message)" $false
} finally {
    if ($script:ncProc) {
        try { [IO.File]::WriteAllText($ncStop, 'stop') } catch { }
        Start-Sleep -Milliseconds 300
        if (!$script:ncProc.HasExited) { try { $script:ncProc.Kill() } catch { } }
    }
    if ($script:leftSeat2) { try { $null = Trio @('net', '2', 'rejoin') -Soft } catch { } }
    if ($script:voteChanged) { try { $null = Trio @('config', 'set', 'exitVoteSeconds', '1') -Soft } catch { } }
    $null = Trio @('godkeep', 'off') -Soft
    $null = Trio @('god', 'all', 'off') -Soft
    if ($recStarted) {
        $stop = Trio @('record', 'stop') -Soft
        if ($stop -and $stop.file) { $script:videoFile = $stop.file }
    }
    $xOk = ($script:failures.Count -eq 0) -and (@($script:rows | Where-Object { !$_.ok }).Count -eq 0)
    $xVideos = @([ordered]@{ section = 'x1-x5'; key = 'mrun/x'; ok = $xOk; file = $script:videoFile; rows = $script:rows.Count })
    [IO.File]::WriteAllText((Join-Path $Out 'videos.json'), (ConvertTo-Json -InputObject $xVideos -Depth 5), $utf8)
    & python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    & python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') > (Join-Path $Out 'saved-compare.json')
    $isoCode = $LASTEXITCODE
    Note "saved games compare exit=$isoCode"
    if ($isoCode -ne 0) { $script:failures += "Saved Games changed (exit=$isoCode)" }
    Save-Rows
    if ($Publish -and $script:videoFile -and (Test-Path -LiteralPath $script:videoFile)) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $bad = @($script:rows | Where-Object { !$_.ok }).Count
        $status = if ($bad -or $script:failures.Count) { "失败 $bad/$($script:rows.Count) 条" } else { "通过 $($script:rows.Count) 条" }
        $env:PYTHONIOENCODING = 'utf-8'
        & python $PublishPy --video $script:videoFile `
            --title "M0 多人专属边 X1-X5（倒地复活、掉线解投票、分票、中途加入与缩放、代表席接管）（$status）" `
            --desc "覆盖 T10 多人专属边全部 5 项（X1 倒地换房 1 HP 复活、X2 投票中掉线自动放行、X3 对白选项 1:1 分票取发起者、X4 2 人难度缩放+一夜排队+回营入座独立复制、X5 席 1 倒地代表席转交席 2 接管房间事件对白）。脚本：tools/milestone/live-mrun-x.ps1。" `
            --task mrun --key 'mrun/x' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha 2>&1 | ForEach-Object { Note "publish x: $_" }
    }
}

Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { Note ($script:failures -join "`n"); exit 1 }
Note 'all X1-X5 checks passed'
