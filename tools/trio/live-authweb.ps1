# 权威进程内置服务器网页（D055）：在权威进程内运行非阻塞 LuaSocket HTTP 服务
# （src/authority/web.lua），状态直接读取权威内存，命令通过 Menu.execute -> Console.execute
# 与 CLI 共用同一分发函数（D037）。
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner authweb --expect 20m --cmd "& .\tools\trio\live-authweb.ps1 -Out <dir> -Publish"
param([string]$Out = "$env:TEMP\h2t-authweb-live", [switch]$Publish, [switch]$NoRecord)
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
function ServerLine([string]$Head) {
    $deadline = (Get-Date).AddSeconds(3)
    do {
        $row = @((SharedRead "$trioRoot\server\profile\Hades2Together\status.txt") -split "`n" | Where-Object { $_ -cmatch "\A$Head " })[0]
        if ($row) { return $row.Trim() }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return ''
}
function GuestView([int]$Seat) {
    $text = SharedRead "$trioRoot\guest$Seat\profile\Hades2Together\view-status.txt"
    $v = Fields (@($text -split "`n" | Where-Object { $_ -cmatch '\AviewGuard ' })[0])
    $p = Fields (@($text -split "`n" | Where-Object { $_ -cmatch '\Apuppets ' })[0])
    return [ordered]@{
        puppets = if ($p.count) { [int]$p.count } else { 0 }
        errors = if ($v.errors) { [int]$v.errors } else { 0 }
    }
}
function Until([scriptblock]$Test, [int]$Seconds = 25) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do { if (& $Test) { return $true }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

function Invoke-Http([string]$Method, [string]$Url, [object]$Body = $null, [hashtable]$Headers = @{}) {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.Timeout = 10000
    $req.ReadWriteTimeout = 10000
    foreach ($k in $Headers.Keys) {
        if ($k -ieq 'Content-Type') { $req.ContentType = $Headers[$k] }
        elseif ($k -ieq 'Origin') { $req.Headers.Add('Origin', $Headers[$k]) }
        else { $req.Headers.Add($k, $Headers[$k]) }
    }
    if ($Method -ceq 'POST' -and $null -ne $Body) {
        $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Body)
        $req.ContentLength = $bytes.Length
        $s = $req.GetRequestStream()
        $s.Write($bytes, 0, $bytes.Length)
        $s.Close()
    }
    try {
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $ct = [string]$resp.ContentType
        $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
        return [ordered]@{ code = $code; contentType = $ct; body = $text }
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if (!$resp) { throw }
        $code = [int]$resp.StatusCode
        $ct = [string]$resp.ContentType
        $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
        return [ordered]@{ code = $code; contentType = $ct; body = $text }
    }
}

$serverConfig = [IO.File]::ReadAllText("$trioRoot\server\Ship\ReturnOfModding\plugins\MuGdxy-Hades2Together\config.lua")
$cfgWebPort = if ($serverConfig -cmatch '(?m)^config\.webPort = (\d+)') { [int]$Matches[1] } else { 27781 }
$expectedVoteSeconds = if ($serverConfig -cmatch '(?m)^config\.exitVoteSeconds = ([0-9.]+)') { [double]$Matches[1] } else { 30 }

python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-before.json') before | Out-Null
$guestErrors0 = @{ 1 = (GuestView 1).errors; 2 = (GuestView 2).errors }
$script:video = $null
if (!$NoRecord) { $null = Trio @('record', 'start', 'authweb') }

try {
    # ---- A1: 权威监听 authWeb，两访客绝不监听 --------------------------------------------------
    $authLine = ServerLine 'authWeb'
    $af = Fields $authLine
    $webPort = if ($af.port -cmatch '\A\d+\z') { [int]$af.port } else { $cfgWebPort }
    $baseUrl = "http://127.0.0.1:$webPort"
    $st0 = Trio @('status')
    $g1Listen = @(); $g2Listen = @()
    if ($st0.instances.guest1.pid) {
        $g1Listen = @(Get-NetTCPConnection -OwningProcess ([int]$st0.instances.guest1.pid) -State Listen -ErrorAction SilentlyContinue)
    }
    if ($st0.instances.guest2.pid) {
        $g2Listen = @(Get-NetTCPConnection -OwningProcess ([int]$st0.instances.guest2.pid) -State Listen -ErrorAction SilentlyContinue)
    }
    $okA1 = $af.state -ceq 'listening' -and $webPort -eq $cfgWebPort -and $g1Listen.Count -eq 0 -and $g2Listen.Count -eq 0
    Row 'A1 权威启用内置 HTTP，访客不监听' "server config webPort=$cfgWebPort；两访客 role=play" '读取 server status.txt authWeb 行并检查两访客进程 TCP Listen 端口' "$authLine；guest1 Listen=$($g1Listen.Count)；guest2 Listen=$($g2Listen.Count)" $okA1
    $null = Check $okA1 "A1: authWeb listening on 127.0.0.1:$webPort; guests listen on 0 ports"

    # ---- A2: GET / 返回自包含中文网页 ------------------------------------------------------------
    $homeResp = Invoke-Http 'GET' "$baseUrl/"
    $okA2 = $homeResp.code -eq 200 -and $homeResp.contentType -like 'text/html*' -and
        $homeResp.body.Contains('权威运维面板') -and $homeResp.body.Contains('/api/status') -and
        $homeResp.body.Contains('/api/cmd') -and !$homeResp.body.Contains('https://') -and !$homeResp.body.Contains('http://')
    Row 'A2 GET / 返回自包含中文运维页' "authWeb 监听 $baseUrl" 'HTTP GET /' "HTTP $($homeResp.code) $($homeResp.contentType) bytes=$($homeResp.body.Length) 含/api/status与/api/cmd 无外部CDN" $okA2
    $null = Check $okA2 "A2: GET / returned self-contained Chinese HTML ($($homeResp.body.Length) bytes)"

    # ---- A3: 进战斗房后 GET /api/status 与 trio status / scale 一致 ------------------------------
    $null = Trio @('god', 'all', 'on')
    $null = Trio @('enter', 'F_Combat01')
    $null = Until {
        $r = Invoke-Http 'GET' "$baseUrl/api/status"
        if ($r.code -ne 200) { return $false }
        $j = $r.body | ConvertFrom-Json
        return $j.room.name -ceq 'F_Combat01' -and $j.onlineCount -eq 2 -and $null -ne $j.scale.battle
    } 30
    $apiStatusResp = Invoke-Http 'GET' "$baseUrl/api/status"
    $apiStatus = $apiStatusResp.body | ConvertFrom-Json
    $trioStatus = Trio @('status')
    $scaleCli = Trio @('scale', 'status')
    $okA3 = $apiStatusResp.code -eq 200 -and
        $apiStatus.role -ceq 'serve' -and
        $apiStatus.onlineCount -eq 2 -and
        @($apiStatus.seats).Count -eq 2 -and
        $apiStatus.seats[0].name -ceq 'Guest1' -and $apiStatus.seats[0].presence.state -ceq 'online' -and
        $apiStatus.seats[1].name -ceq 'Guest2' -and $apiStatus.seats[1].presence.state -ceq 'online' -and
        $apiStatus.room.name -ceq 'F_Combat01' -and
        $trioStatus.seatsOk -eq $true -and
        [double]$apiStatus.exitVote.exitVoteSeconds -eq $expectedVoteSeconds -and
        $apiStatus.scale.enabled -eq $true -and
        $apiStatus.scale.online -eq 2 -and
        $apiStatus.scale.battle.online -eq 2 -and
        [int]$apiStatus.scale.battle.id -eq [int]$scaleCli.server.fields.battle -and
        [double]$apiStatus.scale.battle.hp -eq 1.5 -and
        $apiStatus.scale.line -cmatch '\Ascale enabled=true online=2 ' -and
        $apiStatus.authWeb.state -ceq 'listening'
    Row 'A3 GET /api/status 与 trio 读回一致' 'trio enter F_Combat01（两席在线战斗房）' "HTTP GET $baseUrl/api/status 对照 trio status & trio scale status" "role=$($apiStatus.role) room=$($apiStatus.room.name)#$($apiStatus.room.id) online=$($apiStatus.onlineCount) exitVoteSeconds=$($apiStatus.exitVote.exitVoteSeconds) scale.battle=online:$($apiStatus.scale.battle.online),hp:$($apiStatus.scale.battle.hp) trio.seatsOk=$($trioStatus.seatsOk)" $okA3
    $null = Check $okA3 "A3: /api/status matches trio status & scale status in F_Combat01"

    # ---- A4: POST /api/cmd 与 CLI 同函数 + CSRF / D029 拦截 --------------------------------------
    $cmdScale = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"scale status"}' @{ 'Content-Type' = 'application/json' }
    $cmdScaleJson = $cmdScale.body | ConvertFrom-Json
    $cmdPlayers = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"player list"}' @{ 'Content-Type' = 'application/json' }
    $cmdPlayersJson = $cmdPlayers.body | ConvertFrom-Json
    $cmdCfg = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"config exitVoteSeconds"}' @{ 'Content-Type' = 'application/json' }
    $cmdCfgJson = $cmdCfg.body | ConvertFrom-Json
    $cmdExit = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"exit status"}' @{ 'Content-Type' = 'application/json' }
    $cmdExitJson = $cmdExit.body | ConvertFrom-Json
    $exitServerLine = ServerLine 'exitVote'
    $cmdTestPkg = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"enter F_Test"}' @{ 'Content-Type' = 'application/json' }
    $cmdCsrf = Invoke-Http 'POST' "$baseUrl/api/cmd" '{"cmd":"status"}' @{ 'Content-Type' = 'application/json'; 'Origin' = 'http://evil.example' }

    $okA4 = $cmdScale.code -eq 200 -and $cmdScaleJson.ok -eq $true -and ($cmdScaleJson.lines[1].Trim() -cmatch '\Ascale enabled=true online=2 ') -and
        $cmdPlayers.code -eq 200 -and $cmdPlayersJson.ok -eq $true -and $cmdPlayersJson.lines[0] -ceq 'OK 1:Guest1:up 2:Guest2:up' -and
        $cmdCfg.code -eq 200 -and $cmdCfgJson.ok -eq $true -and $cmdCfgJson.lines[0] -ceq "OK config exitVoteSeconds=$expectedVoteSeconds" -and
        $cmdExit.code -eq 200 -and $cmdExitJson.ok -eq $true -and $cmdExitJson.lines[0] -ceq 'OK exit status' -and ($cmdExitJson.lines[1].Trim() -ceq $exitServerLine) -and
        $cmdTestPkg.code -eq 403 -and $cmdCsrf.code -eq 403
    Row 'A4 POST /api/cmd 同函数与安全边界' 'F_Combat01 在线两席；testPackage 已启用（测试边界）' 'POST scale status / player list / config exitVoteSeconds / exit status / enter F_Test / 跨站 Origin' "scale=$($cmdScale.code):ok=$($cmdScaleJson.ok); playerList=$($cmdPlayersJson.lines[0]); config=$($cmdCfgJson.lines[0]); testPkg=$($cmdTestPkg.code); csrf=$($cmdCsrf.code)" $okA4
    $null = Check $okA4 "A4: POST /api/cmd matches CLI and enforces D029 (403) & CSRF (403)"

    # ---- A5: 两访客木偶呈现 + viewGuard +0 + Saved Games 不变 ------------------------------------
    $g1 = GuestView 1; $g2 = GuestView 2
    $d1 = $g1.errors - $guestErrors0[1]; $d2 = $g2.errors - $guestErrors0[2]
    python "$Repo\tools\trace\isolation.py" snapshot (Join-Path $Out 'saved-after.json') after | Out-Null
    $savedCmp = (python "$Repo\tools\trace\isolation.py" compare (Join-Path $Out 'saved-before.json') (Join-Path $Out 'saved-after.json') | Out-String) | ConvertFrom-Json
    $savedFiles = if ($savedCmp.roots.saved) { $savedCmp.roots.saved.files } else { 0 }
    $okA5 = $g1.puppets -gt 0 -and $g2.puppets -gt 0 -and $d1 -eq 0 -and $d2 -eq 0 -and $savedCmp.equal -eq $true
    Row 'A5 两访客呈现与 Saved Games 隔离' '运行结束前快照对比运行前基线' '检查 guest1/guest2 puppets 与 viewGuard、对比 Saved Games' "guest1 puppets=$($g1.puppets) viewGuard+$d1; guest2 puppets=$($g2.puppets) viewGuard+$d2; savedEqual=$($savedCmp.equal) files=$savedFiles" $okA5
    $null = Check $okA5 "A5: guests puppets=$($g1.puppets)/$($g2.puppets), viewGuard+$d1/+$d2, Saved Games equal=$($savedCmp.equal)"
} catch {
    Note "**ERROR** $_`n$($_.ScriptStackTrace)"
    $script:failures += "error: $_"
} finally {
    if (!$NoRecord) { try { $rec = Trio @('record', 'stop'); $script:video = $rec.file } catch { Note "record stop: $_" } }
    try { $null = Trio @('god', 'all', 'off') -Soft } catch { }
    Save-Rows
    if ($Publish -and $script:video -and (Test-Path -LiteralPath $script:video)) {
        $sha = (& git -C $Repo rev-parse --short HEAD)
        $total = $script:rows.Count
        $bad = @($script:rows | Where-Object { !$_.ok }).Count
        $status = if ($bad -or $script:failures.Count) { "失败 $bad/$total 项" } else { "通过 $total 项" }
        & python "C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py" --video $script:video `
            --title "权威内置 LuaSocket HTTP 运维面板（D055）：$status" `
            --desc "D055：在权威进程内运行非阻塞 LuaSocket HTTP 服务（src/authority/web.lua），GET / 提供零外部依赖自包含中文面板，GET /api/status 直接读取权威内存并与 trio status / scale 一致，POST /api/cmd 与 CLI 共用同一 Console.execute/Menu.handlers（D037）且拦截测试包指令（D029）和跨站 Origin（403）；访客绝不开启监听，木偶与 viewGuard 正常，Saved Games 保持不变。" `
            --task authweb --key 'authweb/live' --readbacks (Join-Path $Out 'readbacks.json') --commit $sha 2>&1 | ForEach-Object { Note "publish: $_" }
    }
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**: $($script:failures -join '; ')"; exit 1 }
Note "`nall authweb checks passed"
