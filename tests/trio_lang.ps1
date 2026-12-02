# Offline test of the trio window language CLI (D065, tools/trio/lang.ps1):
# trio config language writes each instance's language.txt (the /lang=<id>
# launch option of Start-DualInstance), refuses languages the stock
# Languages.sjson lacks, and the readback joins language.txt, the probe's
# lang-status.txt and the game log's "SetLang = <id>". No game runs
# (H2T_TRIO_FAKE_GAME=1: no live switch, no restart).
$ErrorActionPreference = 'Stop'
$repo = (Get-Item "$PSScriptRoot/..").FullName
$failures = New-Object Collections.Generic.List[string]
function Check([bool]$Condition, [string]$What) {
    if ($Condition) { Write-Output "ok   $What" } else { Write-Output "FAIL $What"; $failures.Add($What) }
}
function Fails([scriptblock]$Block, [string]$Pattern) {
    try { & $Block; return $false } catch { return $_.Exception.Message -match $Pattern }
}

$store = Join-Path ([IO.Path]::GetTempPath()) ("h2t-trio-lang-" + [guid]::NewGuid().ToString('N'))
$package = "$store\package"
foreach ($name in 'server', 'guest1', 'guest2') {
    $null = New-Item -ItemType Directory -Force "$package\$name\profile\Hades2Together", "$package\$name\Ship"
}
$null = New-Item -ItemType Directory -Force "$package\server\Content\Game\Text"
[IO.File]::WriteAllText("$package\server\Content\Game\Text\Languages.sjson",
    "{`n  Texts = [`n    { Id = `"en`" DisplayName = `"English`" }`n    { Id = `"zh-CN`" DisplayName = `"x`" }`n    { Id = `"fr`" }`n  ]`n}`n")
[IO.File]::WriteAllText("$package\trio.json", (@{ Root = $package } | ConvertTo-Json))
$env:H2T_TRIO_ROOT = $store
$env:H2T_TRIO_REPO = $repo
$env:H2T_TRIO_FAKE_GAME = '1'
try {
    . "$repo/tools/trio/trio.ps1"
    $info = Get-TrioInfo

    Initialize-TrioLanguage $info
    Check ((Get-DualLanguage "$package\server") -ceq 'zh-CN' -and (Get-DualLanguage "$package\guest2") -ceq 'zh-CN') 'instances without language.txt start in zh-CN'
    Check ((Get-TrioLanguageIds $info) -join ',' -ceq 'en,zh-CN,fr') 'language ids come from the stock Languages.sjson'

    $r = Invoke-TrioAction @('config', 'language', 'en', 'guest2')
    Check ((Get-DualLanguage "$package\guest2") -ceq 'en' -and (Get-DualLanguage "$package\guest1") -ceq 'zh-CN') 'config language <lang> guest2 changes only guest2'
    Check ($r.method.guest2 -ceq 'next-start' -and @($r.targets).Count -eq 1) 'a stopped (fake) instance takes it at the next start'

    $r = Invoke-TrioAction @('config', 'language', 'zh-CN')
    Check (@($r.targets).Count -eq 3 -and (Get-DualLanguage "$package\guest2") -ceq 'zh-CN') 'without a target: all three'
    Check (Fails { Invoke-TrioAction @('config', 'language', 'xx') } 'Unknown language xx') 'an unknown language is refused'
    Check (Fails { Invoke-TrioAction @('config', 'language', 'en', 'guest3') } 'Use trio config language') 'an unknown instance is refused'
    Check ((Get-DualLanguage "$package\guest1") -ceq 'zh-CN') 'a refused command changes nothing'

    [IO.File]::WriteAllText("$package\guest1\language.txt", "zh-CN; rm -rf`n")
    Check ($null -eq (Get-DualLanguage "$package\guest1")) 'a malformed language.txt passes no launch option'
    [IO.File]::WriteAllText("$package\guest1\language.txt", "zh-CN`n")

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    [IO.File]::WriteAllText("$package\guest1\profile\Hades2Together\lang-status.txt",
        "lang=zh-CN id=17 op=set result=ok at=$now`nuiText lang=zh-CN missing=0 keys=none`nshow key=ZeusUpgrade lang=zh-CN text=宙斯`n", (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText("$package\guest1\Ship\Hades II.log",
        "x Localization.cpp:270   INFO| SetLang = en`nx Localization.cpp:270   INFO| SetLang = zh-CN`ny Fonts.cpp ERR| missing font Foo`n")
    $s = Get-TrioLanguageState $info 'guest1'
    Check ($s.configured -ceq 'zh-CN' -and $s.current -ceq 'zh-CN' -and $s.engine -ceq 'zh-CN') 'readback: configured, stock GetLanguage, last SetLang of the log'
    Check ($s.glyphErrors -eq 1 -and $s.uiText -ceq 'lang=zh-CN missing=0 keys=none' -and $s.lastCommand -ceq '17 set ok') 'readback: glyph errors, H2T text table, last command'
    $all = Invoke-TrioAction @('lang')
    Check ($all.guest1.current -ceq 'zh-CN' -and $all.Contains('server') -and $null -eq $all.server.current) 'trio lang lists every window'
    Check (Fails { Invoke-TrioAction @('lang', 'show', 'guest1', 'bad key!') } 'Use trio lang') 'show refuses non-key words'
} finally {
    Remove-Item -LiteralPath $store -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures.Count) { Write-Output "$($failures.Count) failed"; exit 1 }
Write-Output 'all passed'
