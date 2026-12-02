# Live dual-seat combat R/W & mem_fence trace + deviation measurement on trio.
# Run inside trio lock:
#   .\tools\h2t.ps1 trio run --owner combatgraph --expect 15m --wait 1800 --cmd "& .\tools\trio\live-combatgraph.ps1 -Out <dir> [-Publish]"
param(
    [Parameter(Mandatory)][string]$Out,
    [string]$Room = 'F_Combat01',
    [string]$MiniBoss = 'F_Combat02',
    [int]$CombatSeconds = 20,
    [int]$BossSeconds = 20,
    [switch]$Publish,
    [string]$Label = 'combatgraph'
)

$Out = [IO.Path]::GetFullPath($Out)
. "$PSScriptRoot\..\seatctx\p4-common.ps1"

$PublishPy = 'C:\Users\81946\Projects\GenesisSimEngine\agent-server\data\tmp\Es3xLA5-iG7B\site\h2t-videos\publish.py'
$script:readbacks = New-Object Collections.Generic.List[object]
$script:video = $null

function TrioSoft([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    $text = (& "$Repo\tools\h2t.ps1" trio @Words 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if (!$code -and $text -cmatch 'WriteErrorException') { $code = 1 }
    Note ("``trio $($Words -join ' ')``  exit=$code`n``````json`n$($text.Trim())`n``````")
    try { return [ordered]@{ code = $code; json = ($text | ConvertFrom-Json); text = $text } }
    catch { return [ordered]@{ code = $code; json = $null; text = $text } }
}

function CopyIfExists([string]$Src, [string]$Dst) {
    if (Test-Path -LiteralPath $Src) {
        $parent = Split-Path -Parent $Dst
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
    }
}

function GrantStatusBoons {
    foreach ($t in @('HestiaWeaponBoon', 'ZeusSpecialBoon', 'EffectVulnerabilityMetaUpgrade')) {
        $null = TrioSoft @('trait', '1', 'add', $t)
    }
    foreach ($t in @('AphroditeWeaponBoon', 'HeraSpecialBoon', 'DemeterCastBoon', 'EffectVulnerabilityMetaUpgrade')) {
        $null = TrioSoft @('trait', '2', 'add', $t)
    }
}

function RunCombatPhase([string]$Tag, [string]$Map, [int]$Seconds) {
    $dir = Join-Path $Out $Tag
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Note "`n## $Tag ($Map)"
    $null = Trio @('reset', 'new', $Map, '--preset', 'P2')
    $g = Trio @('wait', "guests=$Map", '--timeout', '60')
    $b = Trio @('wait', 'barrier=running', '--timeout', '30')
    Note "entered ${Map}: guestsOk=$([bool]$g) barrierOk=$([bool]$b)"
    $null = Trio @('god', 'all', 'lock')
    GrantStatusBoons

    $runName = "combatgraph_$Tag"
    $null = Trio @('serialtrace', 'on', "run=$runName", 'cap=400')
    $null = TrioSoft @('serialtrace', 'guest', '1', 'on', "run=$runName", 'cap=200')
    $null = TrioSoft @('serialtrace', 'guest', '2', 'on', "run=$runName", 'cap=200')

    $null = Trio @('bots', 'start', '--seconds', "$Seconds", '--aim', 'target')
    $cw = TrioSoft @('wait', 'cleared', '--timeout', "$($Seconds + 12)")
    $bs = TrioSoft @('bots', 'stop')
    Note "bots done ($Tag): clearedCode=$($cw.code)"

    $dump = Trio @('serialtrace', 'dump', $dir)
    Note "serialtrace dump ($Tag): $($dump.serialtrace)"
    $null = TrioSoft @('parity', (Join-Path $dir 'parity.md'))
    CopyIfExists "$trioRoot\server\profile\Hades2Together\dual-hits.tsv" (Join-Path $dir 'dual-hits.tsv')
    CopyIfExists "$trioRoot\server\profile\Hades2Together\status.txt" (Join-Path $dir 'server-status.txt')
    foreach ($s in 1, 2) {
        CopyIfExists "$trioRoot\guest$s\profile\Hades2Together\view-status.txt" (Join-Path $dir "guest$s-view-status.txt")
        CopyIfExists "$trioRoot\guest$s\profile\Hades2Together\dual-ownfire.tsv" (Join-Path $dir "guest$s-ownfire.tsv")
    }
    $g1 = GuestView 1
    $g2 = GuestView 2
    Note "guests ($Tag): g1 puppets=$($g1.puppets) err=$($g1.errors), g2 puppets=$($g2.puppets) err=$($g2.errors)"
    $script:readbacks.Add([ordered]@{
        phase = $Tag
        map = $Map
        cleared = ($cw.code -eq 0)
        trace = $dump.serialtrace
        bots = if ($bs.json -and $bs.json.state) { $bs.json.state } else { $null }
        guest1Puppets = $g1.puppets
        guest2Puppets = $g2.puppets
    }) | Out-Null

    $null = TrioSoft @('serialtrace', 'off')
    $null = TrioSoft @('serialtrace', 'guest', '1', 'off')
    $null = TrioSoft @('serialtrace', 'guest', '2', 'off')
}

try {
    $null = TrioSoft @('god', 'all', 'lock')
    $recStart = TrioSoft @('record', 'start', 'combatgraph-live')
    Note "record start: $($recStart.text.Trim())"

    RunCombatPhase 'phase1' $Room $CombatSeconds
    RunCombatPhase 'phase2' $MiniBoss $BossSeconds
} finally {
    $null = TrioSoft @('bots', 'stop')
    $recStop = TrioSoft @('record', 'stop')
    if ($recStop -and $recStop.json -and $recStop.json.file) { $script:video = $recStop.json.file }
    Note "record stop: $($recStop.text.Trim())"
    $null = TrioSoft @('god', 'all', 'off')
}

$rbPath = Join-Path $Out 'readbacks.json'
[IO.File]::WriteAllText($rbPath, ($script:readbacks | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))

$summary = [ordered]@{
    out = $Out
    video = $script:video
    phases = $script:readbacks
}
[IO.File]::WriteAllText((Join-Path $Out 'summary.json'), ($summary | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))

if ($Publish -and $script:video -and (Test-Path -LiteralPath $script:video) -and (Test-Path -LiteralPath $PublishPy)) {
    $sha = (& git -C $Repo rev-parse --short HEAD)
    $pubScript = Join-Path $Out 'publish_run.py'
    $rbCompact = Join-Path $Out 'readbacks_compact.json'
    $pyCode = @'
import json, pathlib, subprocess, sys
pub, vid, rb_raw_path, rb_out_path, sha = sys.argv[1:6]
rows = json.loads(pathlib.Path(rb_raw_path).read_text(encoding="utf-8"))
compact = []
for r in rows:
    b = r.get("bots") or {}
    s1 = (b.get("seats") or {}).get("1") or {}
    s2 = (b.get("seats") or {}).get("2") or {}
    compact.append({
        "phase": r.get("phase"), "map": r.get("map"), "cleared": r.get("cleared"),
        "hits": f"s1={s1.get('hits')} s2={s2.get('hits')}",
        "damage": f"s1={s1.get('damage')} s2={s2.get('damage')}",
        "kills": f"s1={s1.get('kills')} s2={s2.get('kills')}",
        "trace": r.get("trace"),
    })
pathlib.Path(rb_out_path).write_text(json.dumps(compact, ensure_ascii=False, indent=2), encoding="utf-8")
title = "\u6218\u6597\u8ba1\u7b97\u56fe\u5b9e\u673a\uff1a\u53cc\u5e2d\u8de8\u795e\u72b6\u6001\u6548\u679c\u6218\u6597\u4e0e mem_fence \u91c7\u6837"
desc = (
    "\u53cc\u5e2d\u81ea\u52a8\u6218\u6597\u91c7\u6837\uff08tools/trio/live-combatgraph.ps1\uff09\uff1a"
    "F_Combat01 + F_Combat02 \u4e24\u573a\u6218\u6597\uff0c\u5e2d 1 \u643a Hestia+Zeus+\u6e90\u8d77\u3001"
    "\u5e2d 2 \u643a Aphrodite+Hera+Demeter+\u6e90\u8d77\uff0c\u5b9e\u6d4b\u8de8\u5e2d\u72b6\u6001 mem_fence \u89e6\u53d1\u9891\u7387\u4e0e\u672c\u5730\u9884\u6d4b\u504f\u5dee\u3002"
)
subprocess.check_call([sys.executable, pub, "--video", vid, "--title", title, "--desc", desc, "--task", "combatgraph", "--key", "combatgraph/live", "--readbacks", rb_out_path, "--commit", sha])
'@
    [IO.File]::WriteAllText($pubScript, $pyCode, (New-Object Text.UTF8Encoding $false))
    & python $pubScript $PublishPy $script:video $rbPath $rbCompact $sha 2>&1 | ForEach-Object { Note "publish: $_" }
}

$logPath = Join-Path $Out 'live.md'
[IO.File]::WriteAllLines($logPath, $script:log, (New-Object Text.UTF8Encoding $false))
Write-Host "live-combatgraph done: $Out video=$($script:video)"
