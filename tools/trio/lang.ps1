# Window language of the trio instances (D065, docs/trio.md "界面语言").
# The language is an asset choice of each game window, not world state.
#
# Source (stock engine, Hades2.exe): the launch option /lang=<id> ("Set the
# game's language", option set "l|lang="); Localization.cpp logs
# "SetLang = <id>" in Ship\Hades II.log. A normal install keeps the player's
# choice in the profile settings (field Language) under the real Saved Games
# folder; the trio instances run with /AllowSaveLoad=false and must not touch
# that folder (D040), so each instance keeps its language in
# <package>\<instance>\language.txt, which trio start passes as /lang=<id>
# (tools/dual/dual.ps1 Start-DualInstance). A running instance switches live
# through the stock SetLanguage (tools/dual/lang.lua in its probe); if the
# readback does not follow, the instance restarts with the new option.
# Dot-sourced by tools/trio/trio.ps1.

$script:TrioDefaultLanguage = 'zh-CN'

# Language ids of the stock Languages.sjson of the server copy.
function Get-TrioLanguageIds($Info) {
    $path = "$($Info.Root)\server\Content\Game\Text\Languages.sjson"
    $text = Read-DualText $path
    if (!$text) { return @('en', 'zh-CN') }
    return @([regex]::Matches($text, 'Id\s*=\s*"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
}

# An instance without language.txt starts in the trio default (zh-CN).
function Initialize-TrioLanguage($Info) {
    foreach ($name in $script:TrioNames) {
        $dir = "$($Info.Root)\$name"
        if ((Test-Path -LiteralPath $dir) -and !(Test-Path -LiteralPath "$dir\language.txt")) {
            [IO.File]::WriteAllText("$dir\language.txt", "$script:TrioDefaultLanguage`n")
        }
    }
}

# configured (language.txt), current (stock GetLanguage via the probe),
# engine (last "SetLang = " of this process's game log), glyph errors in that
# log (missing font / glyph index outside the sprite font), H2T's text table line.
function Get-TrioLanguageState($Info, [string]$Name) {
    $profile = Get-TrioProfile $Info $Name
    $status = Read-DualText "$profile\lang-status.txt"
    $first = if ($status) { ($status -split "`r?`n")[0] } else { '' }
    $fields = Read-DualFields $first
    $log = "$($Info.Root)\$Name\Ship\Hades II.log"
    $engine = $null; $glyph = 0
    if (Test-Path -LiteralPath $log) {
        $lines = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
        $set = @($lines | Where-Object { $_ -match 'SetLang = (\S+)' } | ForEach-Object { if ($_ -match 'SetLang = (\S+)') { $Matches[1] } })
        if ($set.Count) { $engine = $set[-1] }
        $glyph = @($lines | Where-Object { $_ -match 'missing font|out of SpriteFont|Fonts not found' }).Count
    }
    $age = if ($fields.at) { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$fields.at } else { $null }
    return [ordered]@{
        configured = Get-DualLanguage "$($Info.Root)\$Name"
        current = $fields.lang; engine = $engine; glyphErrors = $glyph
        lastCommand = if ($fields.id) { "$($fields.id) $($fields.op) $($fields.result)" } else { $null }
        uiText = if ($status -match '(?m)^uiText (.*)$') { $Matches[1].Trim() } else { $null }
        readbackAgeSeconds = $age
    }
}

function Send-TrioLanguageCommand($Info, [string]$Name, [string]$Line) {
    $id = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    [IO.File]::WriteAllText("$(Get-TrioProfile $Info $Name)\lang-set.txt", "$id $Line`n")
    return "$id"
}

# Polls lang-status.txt until the probe took command $Id (and, given, reports
# language $Lang). Returns the status text or $null on timeout.
function Wait-TrioLanguageReply($Info, [string]$Name, [string]$Id, [string]$Lang, [int]$TimeoutSeconds) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $text = Read-DualText "$(Get-TrioProfile $Info $Name)\lang-status.txt"
        if ($text) {
            $f = Read-DualFields (($text -split "`r?`n")[0])
            if ($f.id -ceq $Id -and (!$Lang -or $f.lang -ceq $Lang)) { return $text }
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return $null
}

# trio config language <lang> [server|guest1|guest2|all]
function Set-TrioLanguage($Info, [string]$Lang, [string]$Target) {
    $ids = Get-TrioLanguageIds $Info
    if ($ids -cnotcontains $Lang) { throw "Unknown language $Lang (stock Languages.sjson: $($ids -join ', '))." }
    $names = if (!$Target -or $Target -ceq 'all') { $script:TrioNames } elseif ($script:TrioNames -ccontains $Target) { @($Target) } else { throw 'Use trio config language <lang> [server|guest1|guest2|all].' }
    $result = [ordered]@{ language = $Lang; targets = $names; method = [ordered]@{} }
    $restart = @()
    foreach ($name in $names) {
        [IO.File]::WriteAllText("$($Info.Root)\$name\language.txt", "$Lang`n")
        if ((Test-TrioFake) -or !(Get-DualProcess $Info $name)) { $result.method[$name] = 'next-start'; continue }
        $id = Send-TrioLanguageCommand $Info $name "set $Lang"
        if (Wait-TrioLanguageReply $Info $name $id $Lang 10) { $result.method[$name] = 'live' }
        else { $restart += $name; $result.method[$name] = 'restart' }
    }
    if ($restart.Count) {
        foreach ($name in $restart) {
            $process = Get-DualProcess $Info $name
            if ($process) { $process.Kill(); $null = $process.WaitForExit(10000) }
        }
        $result.restart = Start-Trio $Info
    }
    Write-TrioEvent $Info "language $Lang $($names -join ',') $(@($result.method.Keys | ForEach-Object { "$_=$($result.method[$_])" }) -join ' ')"
    $result.state = [ordered]@{}
    foreach ($name in $script:TrioNames) { $result.state[$name] = Get-TrioLanguageState $Info $name }
    return $result
}

# trio lang [show|lines <server|guest1|guest2|all> <key> ...]: the language readback of
# every window; show resolves stock text keys in each named window (GetDisplayName),
# lines does it for every line of one stock textLines set (its Cue ids).
function Invoke-TrioLang($Info, [string[]]$Words) {
    if ($Words.Count -eq 1) {
        $out = [ordered]@{}
        foreach ($name in $script:TrioNames) { $out[$name] = Get-TrioLanguageState $Info $name }
        return $out
    }
    if ($Words.Count -lt 4 -or $Words[1] -cnotin 'show', 'lines' -or ($Words[1] -ceq 'lines' -and $Words.Count -ne 4) -or ($Words[2] -cnotin $script:TrioNames -and $Words[2] -cne 'all') -or
        @($Words | Select-Object -Skip 3 | Where-Object { $_ -cnotmatch '\A[A-Za-z0-9_]{1,128}\z' }).Count) {
        throw 'Use trio lang | trio lang show <server|guest1|guest2|all> <textKey> ... | trio lang lines <server|guest1|guest2|all> <TextLinesName>'
    }
    $names = if ($Words[2] -ceq 'all') { $script:TrioNames } else { @($Words[2]) }
    $keys = @($Words | Select-Object -Skip 3)
    $out = [ordered]@{}
    foreach ($name in $names) {
        $id = Send-TrioLanguageCommand $Info $name "$($Words[1]) $($keys -join ' ')"
        $text = Wait-TrioLanguageReply $Info $name $id $null 5
        if (!$text) { throw "trio lang show: no reply from $name within 5 s." }
        $rows = @(($text -split "`r?`n") | Where-Object { $_ -cmatch '^show ' } | ForEach-Object {
            if ($_ -cmatch '^show key=(\S+) lang=(\S+) text=(.*)$') { [ordered]@{ key = $Matches[1]; lang = $Matches[2]; text = $Matches[3] } } })
        $out[$name] = $rows
    }
    return $out
}
