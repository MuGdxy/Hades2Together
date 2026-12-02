# Test-only live readback of the window language (D065, docs/trio.md "界面语言").
# Run inside trio run (it holds the lock):
#   .\tools\h2t.ps1 trio run --owner lang --expect 40m --wait 3600 --cmd "& .\tools\trio\live-lang.ps1 -Out <dir>"
# Each phase is "pre-state -> one action -> readback" (D035) and recorded (D042):
#   launch   pre: language.txt zh-CN for all three; action: trio stop + recover
#            (the stock /lang=zh-CN launch option); readback: stock GetLanguage and
#            the engine log "SetLang = zh-CN" of every window, no glyph errors.
#   loot     pre: trio loot ZeusUpgrade; action: trio enter F_Combat01 -> refused:
#            on a save with no completed run F_Combat01 offers its stock first-run
#            table (Apollo boons) whatever god drops (lang review (a)).
#   combat   pre: trio loot none (the stock first-run reward, ApolloUpgrade);
#            action: trio enter F_Combat01 -> each window zh-CN.
#   dialogue pre: env clear, reward in the room; action: reward take 1; the played
#            textLines (dual-dialogue.txt) or else the stock set ApolloFirstPickUp:
#            every window resolves its lines (Cue ids) with the stock
#            GetDisplayName in its own language.
#   menu     action: wait menu 1 -> the offered boons (reward list 1) resolved in
#            every window: zh-CN text.
#   exitvote pre: exitVoteSeconds 30, door unlocked, trio door; action: exit 1 start
#            -> the prompt texts of the server and both guests in zh-CN; then
#            guest2 switched to en (live) -> the same vote, guest1 zh-CN, guest2 en.
#   mixed    guest1 zh-CN, guest2 en: the same dialogue lines resolve in each
#            window's own language.
# At the end: exitVoteSeconds back to 1, all windows zh-CN (the trio default).
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Out)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$null = New-Item -ItemType Directory -Path $Out -Force
. "$Repo\tools\milestone\live-common.ps1"
$package = Join-Path ($(if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" })) 'package'
$names = 'server', 'guest1', 'guest2'
$cjk = '[㐀-鿿]'

function LangState { return Trio @('lang') }
function Langs($S) { return (@($names | ForEach-Object { "$_=$($S.$_.current)/engine=$($S.$_.engine)/glyph=$($S.$_.glyphErrors)/uiMissing=$(if ($S.$_.uiText -cmatch 'missing=(\d+)') { $Matches[1] } else { '?' })" }) -join '; ') }
function AllIn($S, [hashtable]$Want) {
    $ok = $true
    foreach ($n in $names) {
        $w = $Want[$n]
        $ok = (Check ($S.$n.current -ceq $w) "$n stock GetLanguage = $w (got $($S.$n.current))") -and $ok
        $ok = (Check ($S.$n.glyphErrors -eq 0) "$n no glyph errors in its game log ($($S.$n.glyphErrors))") -and $ok
        $ok = (Check ($S.$n.uiText -cmatch "lang=$w missing=0") "$n H2T text table in $w, no missing key ($($S.$n.uiText))") -and $ok
    }
    return $ok
}
# Resolved rows of trio lang show|lines: each window's texts must be in its language.
function Resolved($R, [hashtable]$Want) {
    $ok = $true; $parts = @()
    foreach ($n in $names) {
        $rows = @($R.$n)
        $ok = (Check ($rows.Count -gt 0) "$n resolved $($rows.Count) keys") -and $ok
        foreach ($row in $rows) {
            $isCjk = $row.text -cmatch $cjk
            $good = $row.lang -ceq $Want[$n] -and $row.text -and $row.text -cne $row.key -and ($(if ($Want[$n] -like 'zh*') { $isCjk } else { !$isCjk }))
            $ok = (Check $good "$n $($row.key) [$($row.lang)] = $($row.text)") -and $ok
        }
        if ($rows.Count) { $parts += "$n[$($rows[0].lang)] $($rows[0].key)=$($rows[0].text)" }
    }
    return @($ok, ($parts -join ' | '))
}
function PromptTexts([string]$Name) {
    $file = if ($Name -ceq 'server') { "$package\server\profile\Hades2Together\status.txt" } else { "$package\$Name\profile\Hades2Together\view-status.txt" }
    $text = if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllText($file) } else { '' }
    $out = [ordered]@{}
    foreach ($m in [regex]::Matches($text, '(?m)^exitPromptText key=(\w+) id=\d+ exists=(\w+) text=(.*?)\r?$')) { $out[$m.Groups[1].Value] = $m.Groups[3].Value }
    return $out
}
function WaitPrompt([string]$Name, [string]$Pattern, [int]$Seconds) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $p = PromptTexts $Name
        if ($p.title -and $p.title -cmatch $Pattern) { return $p }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return PromptTexts $Name
}
$all = @{ server = 'zh-CN'; guest1 = 'zh-CN'; guest2 = 'zh-CN' }
$mixed = @{ server = 'zh-CN'; guest1 = 'zh-CN'; guest2 = 'en' }
$recording = $false
function Rec([string]$Label) { if ($script:recording) { $null = Trio @('record', 'stop') -Soft }; $null = Trio @('record', 'start', $Label); $script:recording = $true }

try {
    # ---- launch: the stock launch option ------------------------------------
    Note "`n## launch"
    $set = Trio @('config', 'language', 'zh-CN', 'all')
    Note "config language methods: $(($set.method | ConvertTo-Json -Compress))"
    $null = Trio @('stop')
    $null = Trio @('recover')
    $null = Trio @('reset', 'safe')
    Rec 'lang-launch'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do { $s = LangState; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline -and @($names | Where-Object { $s.$_.current -cne 'zh-CN' -or $s.$_.uiText -notmatch 'lang=zh-CN' }).Count)
    $ok = AllIn $s $all
    $ok = (Check (@($names | Where-Object { $s.$_.engine -cne 'zh-CN' }).Count -eq 0) "engine log SetLang = zh-CN in every fresh window") -and $ok
    Row 'launch' 'language.txt = zh-CN for server, guest1, guest2' 'trio stop + trio recover (/lang=zh-CN)' (Langs $s) $ok

    # ---- combat room ---------------------------------------------------------
    Note "`n## combat"
    Rec 'lang-combat'
    $null = Trio @('loot', 'ZeusUpgrade')
    $refused = Trio @('enter', 'F_Combat01') -Soft
    $fp = Trio @('fingerprint')
    $enterText = [IO.File]::ReadAllText("$package\server\profile\Hades2Together\dual-enter-status.txt").Trim()
    $ok = (Check ($null -eq $refused -and $enterText -cmatch 'unreachable') "enter refused the unreachable loot ($enterText)") -and
        (Check ($fp.server.room -cne 'F_Combat01') "not moved to F_Combat01 ($($fp.server.room))")
    Row 'loot pre-state' 'safe room, 0 completed runs; trio loot ZeusUpgrade' 'trio enter F_Combat01' "$enterText; room $($fp.server.room)" $ok
    $null = Trio @('loot', 'none')
    $null = Trio @('enter', 'F_Combat01')
    $null = Trio @('wait', 'barrier=running', '--timeout', '30')
    $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '30') -Soft
    $s = LangState
    $ok = AllIn $s $all
    Row 'combat' 'safe room, all windows zh-CN, stock first-run reward' 'trio enter F_Combat01' ("room F_Combat01; " + (Langs $s)) $ok

    # ---- dialogue (stock Apollo pickup lines) -----------------------------------
    Note "`n## dialogue"
    $null = Trio @('env', 'clear')
    $rid = Trio @('wait', 'reward', '--timeout', '30')
    $id = "$($rid.value)"
    Rec 'lang-dialogue'
    $null = Trio @('reward', 'take', '1', $id)
    $null = Trio @('wait', 'dialogue=playing', '--timeout', '5') -Soft
    $dlg = [IO.File]::ReadAllText("$package\server\profile\Hades2Together\dual-dialogue.txt").Trim()
    $played = if ($dlg -cmatch 'name=(\w+)') { $Matches[1] } else { 'none' }
    Note "dialogue: $dlg"
    # The CLI reward take opens the seat's boon menu without the stock pickup dialogue
    # (no textLines played on h2t-development; the guest dialogue view is the dialog
    # task's). The readback is the stock first-meeting set ApolloFirstPickUp (or the set
    # that played): every window resolves its line keys in its own language.
    $textLines = if ($played -cne 'none') { $played } else { 'ApolloFirstPickUp' }
    $script:dialogueLines = $textLines
    $r = Trio @('lang', 'lines', 'all', $textLines)
    $res = Resolved $r $all
    Row 'dialogue (zh-CN)' "cleared F_Combat01, all windows zh-CN; played textLines: $played" "reward take 1 $id; lang lines all $textLines" $res[1] $res[0]
    $null = Trio @('wait', 'dialogue=idle', '--timeout', '90') -Soft

    # ---- reward menu ----------------------------------------------------------
    Note "`n## menu"
    $null = Trio @('wait', 'menu', '1', '--timeout', '30') -Soft
    $list = Trio @('reward', 'list', '1')
    $opts = @(@($list.rows) | ForEach-Object { if ("$_" -cmatch 'option name=(\w+)') { $Matches[1] } } | Where-Object { $_ })
    $ok = Check ($opts.Count -gt 0) "the boon menu offers $($opts.Count) options ($($opts -join ','))"
    if ($ok) {
        $r = Trio (@('lang', 'show', 'all') + $opts)
        $res = Resolved $r $all
        Row 'menu (zh-CN)' 'Apollo boon menu open for seat 1' "reward list 1 -> lang show all $($opts -join ' ')" $res[1] ($res[0] -and $ok)
        $null = Trio @('reward', 'choose', '1', $opts[0]) -Soft
    } else { Row 'menu (zh-CN)' 'Apollo boon menu' 'reward list 1' (@($list.rows) -join '; ') $false }

    # ---- exit vote: the same vote, zh-CN windows, then a mixed pair ----------
    Note "`n## exitvote"
    $null = Trio @('config', 'set', 'exitVoteSeconds', '30')
    $null = Trio @('wait', 'door=unlocked', '--timeout', '30') -Soft
    $null = Trio @('door', 'F_Combat02') -Soft
    Rec 'lang-exitvote'
    $null = Trio @('exit', '1', 'start')
    $p = [ordered]@{}
    foreach ($n in $names) { $p[$n] = WaitPrompt $n $cjk 10 }
    $ok = $true
    foreach ($n in $names) {
        $ok = (Check ("$($p[$n].title)$($p[$n].timer)$($p[$n].votes)" -cmatch $cjk -and $p[$n].title -cmatch '发起出门投票') "$n prompt zh-CN: $($p[$n].title) / $($p[$n].timer) / $($p[$n].votes)") -and $ok
    }
    Row 'exit vote (zh-CN)' 'door unlocked, exitVoteSeconds 30, all windows zh-CN' 'exit 1 start' "server: $($p.server.title) | guest1: $($p.guest1.title) / $($p.guest1.votes) | guest2: $($p.guest2.title)" $ok

    $set = Trio @('config', 'language', 'en', 'guest2')
    $p2 = WaitPrompt 'guest2' '^Exit vote by' 10
    $p1 = PromptTexts 'guest1'
    $s = LangState
    $ok = AllIn $s $mixed
    $ok = (Check ($p2.title -cmatch '^Exit vote by' -and "$($p2.title)$($p2.votes)$($p2.timer)" -cnotmatch $cjk) "guest2 prompt en: $($p2.title) / $($p2.timer) / $($p2.votes)") -and $ok
    $ok = (Check ($p1.title -cmatch '发起出门投票') "guest1 prompt still zh-CN: $($p1.title) / $($p1.votes)") -and $ok
    Row 'exit vote (zh-CN + en)' 'the same vote open; guest2 switched live to en' "config language en guest2 ($($set.method.guest2))" "guest1: $($p1.title) / $($p1.votes) | guest2: $($p2.title) / $($p2.votes)" $ok
    $null = Trio @('exit', '1', 'confirm') -Soft
    $null = Trio @('exit', '2', 'confirm') -Soft
    $null = Trio @('wait', 'exit=go', '--timeout', '35') -Soft

    # ---- the same dialogue lines in a zh-CN and an en window -------------------
    Note "`n## mixed dialogue"
    if ($script:dialogueLines -and $script:dialogueLines -cne 'none') {
        $r = Trio @('lang', 'lines', 'all', $script:dialogueLines)
        $res = Resolved $r $mixed
        Row 'dialogue (zh-CN + en)' 'guest1 zh-CN, guest2 en' "lang lines all $($script:dialogueLines)" $res[1] $res[0]
    }
} finally {
    if ($recording) { try { $null = Trio @('record', 'stop') } catch { Note "record stop failed: $_" } }
    try { $null = Trio @('config', 'set', 'exitVoteSeconds', '1') } catch { Note "exitVoteSeconds restore failed: $_" }
    try { $null = Trio @('config', 'language', 'zh-CN', 'all') } catch { Note "language restore failed: $_" }
    Save-Rows
}
if ($script:failures.Count) { Note "`n**$($script:failures.Count) failure(s)**"; exit 1 }
Note "`nall language checks passed"
