# Players carry their own state in and out (D088, docs/scale.md §8) on the resident trio. Every edge is
# "pre-state (CLI) -> one action (a join or a leave) -> readback on the server, the window and the file":
#   K1 bring        pre: reset safe (a night), seat 2's world wallet MetaCurrency 333, seat 2 left, and a closure
#                        file in guest 2's H2T folder (tools/trio/closure.lua make) with MetaCurrency 4242 plus a story
#                        key, a world key and a main story line (to be dropped) and a personal line
#                   action: net 2 rejoin (the window brings its closure)
#                   post: seat 2 MetaCurrency 4242 and its personal line; story key, world key, main story line not
#                         written; server closure lastAdopt dropped=3; window closureFile state=adopted; file -> .adopted
#   K2 leave        pre: K1, seat 2 MetaCurrency 555, guest 2's closures folder removed   action: trio leave 2
#                   post: guest 2's Guest2.h2tclosure decodes, holds only the personal partition (notPersonal=none),
#                         MetaCurrency 555, no story key; seat 2 offline (closed); server sent=1 with the file's digest
#   K3 rejoin       pre: K2 (the file written on leave)                   action: net 2 rejoin
#                   post: the window brings it once (adopted), seat 2 MetaCurrency still 555
#   K4 clone        pre: wallet set 1 777 / 2 333, the night ended by CLI (both seats down: retail returns to the
#                        crossroads)                                      action: a brand-new identity joins (newcomer.lua)
#                   post: seated (hub), copied a random online player (origins Newcomer<GuestN>, the same wallet)
#   K5 clone pick   pre: K4, trio clone Picked 2 (the hash default for Picked would be Guest1)   action: a second brand-new identity joins
#                   post: origins Picked<Guest2, the wallet of seat 2
# The trio run's real Saved Games guard (compare before/after) is the isolation readback.
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner scale --expect 30m --wait 1800 --cmd "& .\tools\trio\live-closure.ps1 -Out <dir> -Publish"
param([string]$Out = "$env:TEMP\h2t-closure-live", [switch]$Publish, [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$Repo\tools\milestone\live-common.ps1"

$store = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { Join-Path $env:USERPROFILE 'Hades2Together\trio-shared' }
$trioRoot = ([IO.File]::ReadAllText("$store\package\trio.json") | ConvertFrom-Json).Root
function SharedRead([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
            try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        } catch [IO.FileNotFoundException] { return '' } catch [IO.DirectoryNotFoundException] { return '' } catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    }
    return ''
}
function Fields([string]$Line) {
    $f = [ordered]@{}
    foreach ($m in [regex]::Matches($Line, '(\w+)=(\S+)')) { $f[$m.Groups[1].Value] = $m.Groups[2].Value }
    return $f
}
function LineOf([string]$Path, [string]$Head) {
    $deadline = (Get-Date).AddSeconds(2)
    do {
        $row = @((SharedRead $Path) -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return ''
}
$serverStatus = "$trioRoot\server\profile\Hades2Together\status.txt"
function ServerLine([string]$Head) { return LineOf $serverStatus $Head }
function GuestLine([int]$Seat, [string]$Head) { return LineOf "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt" $Head }
function Until([scriptblock]$Test, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { if (& $Test) { return $true }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}
function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=\S+ walletDigest=\S+ (.*)\z') {
            $seat = [int]$Matches[1]  # read before the pair regex below replaces $Matches
            $w = @{ id = $Matches[2]; text = $Matches[3] }
            foreach ($pair in ($Matches[3] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[$seat] = $w
        } elseif ($row -cmatch '\Ainventory (.*)\z') { $out.inventory = $Matches[1] }
        elseif ($row -cmatch '\AseatPersonal ') { $out.line = $row }
    }
    return $out
}
$texlua = (Get-Command texlua.exe -CommandType Application -ErrorAction SilentlyContinue).Source
$luaArgs = @()
if (!$texlua) { $texlua = 'C:\Users\81946\AppData\Local\Programs\MiKTeX\miktex\bin\x64\luatex.exe'; $luaArgs = @('--luaonly') }
function ClosureTool([string[]]$ToolArgs) {
    $ErrorActionPreference = 'Continue'
    $text = (& $texlua @luaArgs "$Repo\tools\trio\closure.lua" @ToolArgs 2>&1 | Where-Object { "$_" -notmatch 'MiKTeX' } | Out-String).Trim()
    $ErrorActionPreference = 'Stop'
    Note "closure.lua $($ToolArgs -join ' ') -> $text"
    return $text
}
$closures2 = "$trioRoot\guest2\profile\Hades2Together\closures"
$file2 = "$closures2\Guest2.h2tclosure"; $adopted2 = "$closures2\Guest2.adopted"
$serverConfig = [IO.File]::ReadAllText("$trioRoot\server\Ship\ReturnOfModding\plugins\MuGdxy-Hades2Together\config.lua")
$playerPort = if ($serverConfig -cmatch '(?m)^config\.playerPort = (\d+)') { [int]$Matches[1] } else { 27780 }
$procs = @()
function Start-Newcomer([string]$Name) {
    $status = Join-Path $Out "$Name.txt"; $stop = Join-Path $Out "$Name.stop"
    Remove-Item -LiteralPath $status, $stop -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath $texlua -ArgumentList ($luaArgs + @("`"$Repo\tools\trio\newcomer.lua`"", $Name, "$playerPort", "`"$status`"", "`"$stop`"")) -WindowStyle Hidden -PassThru
    $script:procs += [ordered]@{ proc = $p; stop = $stop }
    return $status
}
function NewcomerState([string]$Status) { return Fields ((SharedRead $Status) -replace '\Anewcomer ', '') }

$script:video = $null
$script:left = $false
if (!$NoRecord) { $null = Trio @('record', 'start', 'closure') }
try {
    $null = Trio @('godkeep', 'on')
    $null = Trio @('god', 'all', 'on')

    # ---- K1 bring a closure -------------------------------------------------------------------------
    Note "`n## K1 bring`npre: wallet set 2 MetaCurrency 333, net 2 leave, closure file for Guest2; action: net 2 rejoin"
    $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '333')
    $null = Trio @('net', '2', 'leave'); $script:left = $true
    New-Item -ItemType Directory -Force -Path $closures2 | Out-Null
    Remove-Item -LiteralPath $file2, $adopted2 -ErrorAction SilentlyContinue
    $made = ClosureTool @('make', $file2, 'Guest2', 'Resources.MetaCurrency=4242', 'Resources.HadesSpearPoints=9',
        'WorldUpgrades.WorldUpgradeH2TClosureTest=true', 'TextLinesRecord.CerberusBossOutro01=true', 'TextLinesRecord.H2TClosureOwnLine=true')
    $w0 = Wallets
    $pre = Read-State @('--seat', '2', 'GameState.TextLinesRecord.CerberusBossOutro01', 'GameState.TextLinesRecord.H2TClosureOwnLine', 'GameState.WorldUpgrades.WorldUpgradeH2TClosureTest')
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $null = Until { (Fields (GuestLine 2 'closureFile')).state -cin 'adopted', 'refused', 'send-failed' } 20
    $view = Fields (GuestLine 2 'closureFile')
    $line = ServerLine 'closure seat=2'
    $w1 = Wallets
    $post = Read-State @('--seat', '2', 'GameState.TextLinesRecord.CerberusBossOutro01', 'GameState.TextLinesRecord.H2TClosureOwnLine', 'GameState.WorldUpgrades.WorldUpgradeH2TClosureTest')
    $ok = $w1[2].MetaCurrency -eq 4242 -and $w1.inventory -ceq $w0.inventory -and $post['GameState.TextLinesRecord.H2TClosureOwnLine'] -ceq 'true' -and
        $post['GameState.TextLinesRecord.CerberusBossOutro01'] -ceq $pre['GameState.TextLinesRecord.CerberusBossOutro01'] -and
        $post['GameState.WorldUpgrades.WorldUpgradeH2TClosureTest'] -ceq $pre['GameState.WorldUpgrades.WorldUpgradeH2TClosureTest'] -and
        $line -cmatch 'lastAdopt=adopted:Guest2<Guest2:applied=\d+:refused=0:dropped=3:' -and $view.state -ceq 'adopted' -and
        (Test-Path -LiteralPath $adopted2) -and !(Test-Path -LiteralPath $file2)
    Row 'K1 带个人闭包加入 → 覆盖个人记录、剔除主线/世界键' "席 2 世界里 MetaCurrency=333；闭包文件 MetaCurrency=4242 + 剧情钥匙 HadesSpearPoints + 世界键 WorldUpgrades + 主线句 CerberusBossOutro01 + 个人句（$made）" 'trio net 2 rejoin（访客带闭包加入）' "seat2 MetaCurrency=$($w1[2].MetaCurrency); inventory 前=$($w0.inventory) 后=$($w1.inventory); 个人句=$($post['GameState.TextLinesRecord.H2TClosureOwnLine']) 主线句=$($post['GameState.TextLinesRecord.CerberusBossOutro01']) 世界键=$($post['GameState.WorldUpgrades.WorldUpgradeH2TClosureTest']); $line; 访客 closureFile state=$($view.state) ack=$($view.ack); .adopted=$(Test-Path -LiteralPath $adopted2) .h2tclosure=$(Test-Path -LiteralPath $file2)" $ok
    $null = Check $ok "K1: closure adopted (MetaCurrency 4242, own line), story/world/main story dropped, window adopted, file renamed"

    # ---- K2 leave with the closure ------------------------------------------------------------------
    Note "`n## K2 leave`npre: wallet set 2 MetaCurrency 555, the closures folder removed (the loader creates it: rom.path); action: trio leave 2"
    $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '555')
    Remove-Item -LiteralPath $closures2 -Recurse -Force -ErrorAction SilentlyContinue
    $leave = Trio @('leave', '2'); $script:left = $true
    $show = ClosureTool @('show', $file2, 'Resources.MetaCurrency', 'Resources.HadesSpearPoints', 'WorldUpgrades', 'TextLinesRecord.CerberusBossOutro01', 'TextLinesRecord.H2TClosureOwnLine')
    $sf = Fields $show
    $line = ServerLine 'closure seat=2'
    $pres = ServerLine 'presence seat=2'
    $sentDigest = if ($line -cmatch 'lastSent=\d+:Guest2:\d+:([0-9a-f]+)') { $Matches[1] } else { 'none' }
    $ok = $sf.ok -ceq 'true' -and $sf.identity -ceq 'Guest2' -and $sf.notPersonal -ceq 'none' -and $show -cmatch 'Resources\.MetaCurrency=555' -and
        $show -cmatch 'Resources\.HadesSpearPoints=nil' -and $show -cmatch 'WorldUpgrades=nil' -and $show -cmatch 'TextLinesRecord\.CerberusBossOutro01=nil' -and
        $sf.digest -ceq $sentDigest -and $leave.closureFile.state -ceq 'written' -and $leave.closureFile.dir -ceq 'created' -and $pres -cmatch 'state=offline'
    Row 'K2 退出 → 闭包文件只含个人分区' 'K1 后态；席 2 MetaCurrency=555' 'trio leave 2（访客按产品路径离开）' "$show; 服务器 $line; $pres; 访客 closureFile state=$($leave.closureFile.state) dir=$($leave.closureFile.dir) path=$($leave.closureFile.path) bytes=$($leave.closureFile.bytes)" $ok
    $null = Check $ok "K2: Guest2.h2tclosure written ($($sf.keys) personal keys, notPersonal=none, MetaCurrency 555, digest = sent), seat 2 offline"

    # ---- K3 rejoin brings the new file once ---------------------------------------------------------
    Note "`n## K3 rejoin`npre: K2; action: net 2 rejoin"
    $null = Trio @('net', '2', 'rejoin'); $script:left = $false
    $null = Until { (Fields (GuestLine 2 'closureFile')).state -cin 'adopted', 'refused' } 20
    $view = Fields (GuestLine 2 'closureFile')
    $w3 = Wallets
    $line = ServerLine 'closure seat=2'
    $ok = $view.state -ceq 'adopted' -and $w3[2].MetaCurrency -eq 555 -and $line -cmatch 'adopted=2 ' -and !(Test-Path -LiteralPath $file2)
    Row 'K3 重连带回刚写出的闭包（只带一次）' 'K2 后态（闭包文件已写出）' 'trio net 2 rejoin' "访客 closureFile state=$($view.state); seat2 MetaCurrency=$($w3[2].MetaCurrency); $line; .h2tclosure=$(Test-Path -LiteralPath $file2)" $ok
    $null = Check $ok "K3: brought once and adopted, MetaCurrency 555 kept"

    # ---- K4/K5 brand-new identities clone -----------------------------------------------------------
    Note "`n## K4 clone (default)`npre: wallet set 1 777 / 2 333, both seats down by CLI (retail returns to the crossroads); action: a brand-new identity joins"
    $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '777')
    $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '333')
    $null = Trio @('godkeep', 'off'); $null = Trio @('god', 'all', 'off')
    $null = Trio @('hp', '1', '1'); $null = Trio @('hp', '2', '1')
    $null = Trio @('hurt', '1', '5')
    $null = Until { (ServerLine 'down') -cmatch 'seats=\S*1:down' } 10
    $null = Trio @('hurt', '2', '5')
    $null = Until { (ServerLine 'night') -cmatch 'hub=' -or ((Read-State @('map'))['map'] -cmatch 'Hub') } 90
    $map = (Read-State @('map'))['map']
    $s4 = Start-Newcomer 'Newcomer'
    $null = Until { (NewcomerState $s4).state -cin 'joined', 'error' } 60
    $n4 = NewcomerState $s4
    $w4 = Wallets
    $seat4 = if ($n4.seat -cmatch '\A\d+\z') { [int]$n4.seat } else { 3 }
    $origin = if ($w4.line -cmatch 'origins=\S*Newcomer<(\w+)') { $Matches[1] } else { 'none' }
    $src = @(1, 2 | Where-Object { $w4[$_] -and $w4[$_].id -ceq $origin })[0]
    $ok = $n4.state -ceq 'joined' -and $src -and $w4[$seat4].MetaCurrency -eq $w4[$src].MetaCurrency
    Row 'K4 全新身份 → 默认随机克隆一名在线玩家' "回营 map=$map；席 1 MetaCurrency=777，席 2 MetaCurrency=333" 'newcomer.lua 以全新身份 Newcomer 加入' "newcomer state=$($n4.state) seat=$($n4.seat); 来源=$origin(席 $src); seat$seat4 MetaCurrency=$($w4[$seat4].MetaCurrency); $(ServerLine 'join')" $ok
    $null = Check $ok "K4: Newcomer seated, copied $origin (seat $src)"

    Note "`n## K5 clone (picked)`npre: trio clone Picked 2 (the default would be Guest1); action: a second brand-new identity joins"
    $pick = Trio @('clone', 'Picked', '2')
    $s5 = Start-Newcomer 'Picked'
    $null = Until { (NewcomerState $s5).state -cin 'joined', 'error' } 60
    $n5 = NewcomerState $s5
    $w5 = Wallets
    $seat5 = if ($n5.seat -cmatch '\A\d+\z') { [int]$n5.seat } else { 4 }
    $ok = $n5.state -ceq 'joined' -and $w5.line -cmatch 'Picked<Guest2' -and $w5[$seat5].MetaCurrency -eq $w5[2].MetaCurrency -and $w5[2].MetaCurrency -ne $w5[1].MetaCurrency
    Row 'K5 CLI 指定克隆席 2（默认会选席 1）' 'K4 后态；按身份哈希 Picked 的默认来源是 Guest1' 'trio clone Picked 2；newcomer.lua 以全新身份 Picked 加入' "$($pick.header); newcomer state=$($n5.state) seat=$($n5.seat); seat$seat5 MetaCurrency=$($w5[$seat5].MetaCurrency) 席 2=$($w5[2].MetaCurrency) 席 1=$($w5[1].MetaCurrency); $($w5.line)" $ok
    $null = Check $ok "K5: Picked copied Guest2 as picked, not the default Guest1 (MetaCurrency $($w5[$seat5].MetaCurrency))"
} catch {
    Note "**ERROR** $_`n$($_.ScriptStackTrace)"
    $script:failures += "error: $_"
} finally {
    if ($script:left) { try { $null = Trio @('net', '2', 'rejoin') } catch { Note "rejoin (cleanup): $_" } }
    foreach ($p in $script:procs) { [IO.File]::WriteAllText($p.stop, 'stop') }
    Start-Sleep -Milliseconds 500
    foreach ($p in $script:procs) { if (!$p.proc.HasExited) { $p.proc.Kill() } }
    if (!$NoRecord) { try { $rec = Trio @('record', 'stop'); $script:video = $rec.file } catch { Note "record stop: $_" } }
    try { $null = Trio @('god', 'all', 'off') -Soft; $null = Trio @('godkeep', 'off') -Soft } catch { }
    Save-Rows
    if ($Publish -and $script:video -and (Test-Path -LiteralPath $script:video)) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $total = $script:rows.Count
        $bad = @($script:rows | Where-Object { !$_.ok }).Count
        $status = if ($bad -or $script:failures.Count) { "失败 $bad/$total 项" } else { "通过 $total 项" }
        & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $script:video `
            --title "玩家带自己的个人闭包进出会话：$status" `
            --desc "D088：加入时访客带来的个人闭包先按分区表剔除世界键、剧情钥匙和主线记录，再覆盖该身份的个人记录（确认后文件改名 .adopted，不重复带入）；退出时只把个人闭包交给该玩家，访客写到自己的 H2T 闭包文件（拒绝真实 Saved Games）；全新身份默认随机克隆一名在线玩家，trio clone 可指定。trio 实机（tools/trio/live-closure.ps1），每项为 CLI 前态 → 一个动作 → 读回服务器、访客与文件。" `
            --task scale --key 'scale/closure' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**: $($script:failures -join '; ')"; exit 1 }
Note "`nall closure checks passed"
