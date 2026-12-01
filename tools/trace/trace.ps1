# Test-only backend for `h2t.ps1 trace` and the control page "录制轨迹" button.
# Dot-source this file. Recording connects to the authority's player port as a
# seatless watch connection (the authority needs config.allowWatch = true).

$script:TraceLua = Join-Path $PSScriptRoot 'trace.lua'

function Get-TraceDirectory {
    $path = Join-Path $env:USERPROFILE 'Hades2Together\traces'
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return $path
}

function Get-TraceLuaExe {
    $exe = (Get-Command texlua.exe -CommandType Application -ErrorAction SilentlyContinue).Source
    if (!$exe) { throw 'texlua.exe is not on PATH.' }
    return $exe
}

# Run texlua; success is its exit code alone. stderr lines are kept for the
# error message except MiKTeX's "check for updates" notice, which is not ours.
function Invoke-TraceLua([string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & (Get-TraceLuaExe) $script:TraceLua @Arguments 2>&1 | ForEach-Object { "$_" } |
            Where-Object { $_ -notmatch 'major issue: So far, you have not checked for MiKTeX updates' }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw (($lines | Out-String).Trim()) }
    return $lines
}

function Test-TraceSeconds([string]$Value) {
    return $Value -cmatch '\A[1-9][0-9]{0,3}\z' -and [int]$Value -le 3600
}

# Synchronous record (CLI). Returns the recorder output lines.
function Invoke-TraceRecord([string]$Seconds, [string]$Out, [string]$Seat = '2', [string]$Port = '27780') {
    if (!(Test-TraceSeconds $Seconds)) { throw 'seconds must be 1-3600.' }
    if ($Seat -cnotmatch '\A[1-9][0-9]?\z') { throw 'seat must be a positive integer.' }
    if ($Port -cnotmatch '\A[1-9][0-9]{0,4}\z') { throw 'port must be a TCP port.' }
    $full = [IO.Path]::GetFullPath($Out)
    return Invoke-TraceLua @('record', $Seconds, $full, $Seat, $Port)
}

function Invoke-TraceInfo([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (!(Test-Path -LiteralPath $full -PathType Leaf)) { throw "No trace file: $full" }
    return Invoke-TraceLua @('info', $full)
}

# Control page: start a recording in the background into the traces folder.
function Start-TraceRecord([string]$Seconds, [string]$Seat = '2') {
    if (!(Test-TraceSeconds $Seconds)) { throw 'seconds must be 1-3600.' }
    if ($Seat -cnotmatch '\A[1-9][0-9]?\z') { throw 'seat must be a positive integer.' }
    $dir = Get-TraceDirectory
    $name = 'trace-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.h2tt'
    $file = Join-Path $dir $name
    $log = "$file.log"
    $arguments = @(('"' + $script:TraceLua + '"'), 'record', $Seconds, ('"' + $file + '"'), $Seat)
    $process = Start-Process -FilePath (Get-TraceLuaExe) -ArgumentList $arguments -NoNewWindow -PassThru `
        -RedirectStandardOutput $log -RedirectStandardError "$file.err"
    return [ordered]@{ started = $name; pid = $process.Id; seconds = [int]$Seconds; seat = [int]$Seat }
}

function Get-TraceList {
    $dir = Get-TraceDirectory
    $rows = @(Get-ChildItem -LiteralPath $dir -Filter '*.h2tt' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 10 | ForEach-Object {
        $log = (Get-Content -LiteralPath "$($_.FullName).log" -Raw -ErrorAction SilentlyContinue)
        $err = (Get-Content -LiteralPath "$($_.FullName).err" -Raw -ErrorAction SilentlyContinue)
        [ordered]@{ name = $_.Name; bytes = $_.Length; modified = $_.LastWriteTime.ToString('s')
            result = if ($log) { $log.Trim() } elseif ($err) { $err.Trim() } else { 'recording…' } }
    })
    return [ordered]@{ directory = $dir; traces = $rows }
}

function Invoke-TraceWebInfo([string]$Name) {
    if ($Name -cnotmatch '\Atrace-[0-9]{8}-[0-9]{6}\.h2tt\z') { throw 'Unknown trace name.' }
    return [ordered]@{ name = $Name; info = @(Invoke-TraceInfo (Join-Path (Get-TraceDirectory) $Name)) }
}
