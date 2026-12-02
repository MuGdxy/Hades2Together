# perseat live readbacks on the resident trio (docs/perseat.md). Every edge is
# pre-state (checkpoint / CLI, D035) -> one action -> post-state polled back on
# the server and both guests (D038/D053; guests per docs/testing.md rule 9).
#   take   pre: checkpoint bossF, CLI pushes Hecate to her last stage and kills her
#               (the material on the floor), wallet set 1 MixerFBoss N, wallet set 2 MixerFBoss M
#          action: reward take 1 <drop>   (retail UseConsumableItem in seat 1's context)
#          post: seat 1 N+1, seat 2 M (server `wallet`); guest 1 HUD shows N+1, guest 2 shows M
#   drop   (after p5use: per-seat pickup shares) pre: boss killed, both wallets read;
#          action: boss kill; post: both seats take their share, each wallet +1  [-Drop]
# Run inside the lock:
#   .\tools\h2t.ps1 trio run --owner perseat --expect 20m --cmd "& .\tools\milestone\live-perseat.ps1 -Out <dir>"
param([string]$Out = "$env:TEMP\h2t-perseat", [int]$N = 3, [int]$M = 7, [string[]]$Only = @('take'), [switch]$Drop, [switch]$NoRecord)
$ErrorActionPreference = 'Stop'
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
New-Item -ItemType Directory -Force -Path $Out | Out-Null
. "$PSScriptRoot\live-common.ps1"
$root = if ($env:H2T_TRIO_ROOT) { $env:H2T_TRIO_ROOT } else { "$env:USERPROFILE\Hades2Together\trio-shared" }
$package = "$root\package"

$g = @{ map = 'F_Boss01'; pre = 'F_PreBoss01'; boss = 'Hecate'; drop = 'MixerFBossDrop'; resource = 'MixerFBoss'; cp = 'bossF'; line = '' }
. "$PSScriptRoot\boss-common.ps1"

# A file the game rewrites while we read it: shared read, retried.
function Read-Shared([string]$Path) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            if (!(Test-Path -LiteralPath $Path)) { return '' }
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            try { return (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
        } catch [IO.IOException] { Start-Sleep -Milliseconds 25 }
    }
    throw "cannot read $Path"
}
# One view-status line of a guest as key=value fields.
function Guest-Line([int]$Seat, [string]$Key) {
    $text = Read-Shared "$package\guest$Seat\profile\Hades2Together\view-status.txt"
    foreach ($line in ($text -split "\r?\n")) {
        if ($line.StartsWith("$Key ")) {
            $fields = [ordered]@{ raw = $line }
            foreach ($m in [regex]::Matches($line, '(\w+)=(\S*)')) { $fields[$m.Groups[1].Value] = $m.Groups[2].Value }
            return $fields
        }
    }
    return [ordered]@{ raw = 'none' }
}
# Server wallets: seat -> { resource -> amount } from `trio wallet`.
function Wallets {
    $r = Trio @('wallet')
    $out = @{}
    foreach ($row in @($r.rows)) {
        if ($row -cmatch '\Aseat(\d+) id=(\S+) owner=\S+ digest=(\S+) walletDigest=(\S+) (.*)\z') {
            $seat = [int]$Matches[1]
            $w = @{ id = $Matches[2]; digest = $Matches[3]; walletDigest = $Matches[4]; text = $Matches[5] }
            foreach ($pair in ($Matches[5] -split ',')) { if ($pair -cmatch '\A(\w+)=([0-9.]+)\z') { $w[$Matches[1]] = [double]$Matches[2] } }
            $out[$seat] = $w
        } elseif ($row -cmatch '\Ainventory (.*)\z') { $out.inventory = $Matches[1] }
        elseif ($row -cmatch '\AseatPersonal ') { $out.line = $row }
    }
    return $out
}
function Amount($w, [int]$Seat, [string]$Name) { if ($w[$Seat] -and $w[$Seat].ContainsKey($Name)) { return $w[$Seat][$Name] } else { return 0 } }
# Polls the server wallets until $Test is true (D053), at most $Seconds; returns the last read.
function Wait-Wallets([scriptblock]$Test, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $w = Wallets
        if (& $Test $w) { return $w }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    Note "Wait-Wallets: timed out after $Seconds s"
    return $w
}
# Polls a guest's walletHud until the HUD shows $Amount of $Name (rule 9), at most $Seconds.
function Wait-Hud([int]$Seat, [string]$Name, [double]$Amount, [int]$Seconds = 20) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $h = Guest-Line $Seat 'walletHud'
        if ($h.wallet -and (",$($h.wallet)," -cmatch ",$Name=$([regex]::Escape(('{0:G10}' -f $Amount))),") -and $h.shown -ceq 'true') { return $h }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    Note "Wait-Hud: guest $Seat timed out ($($h.raw))"
    return $h
}
function Guard([int]$Seat) { return [int]("0" + (Guest-Line $Seat 'viewGuard').errors) }
# The guest's drawn puppets (view-status `puppets count=`, rule 9).
function Puppets([int]$Seat) { return "$((Guest-Line $Seat 'puppets').count)" }

function Kill-Boss {
    $null = Push-LastStage $g
    $null = Trio @('boss', 'kill', '--unit', $g.boss, '--timeout', '20')
    $null = Advance-Until @('boss', 'completed', '==', 'true', '--unit', $g.boss)
    $null = Trio @('wait', 'reward', '--timeout', '60') -Soft
    $list = Trio @('reward', 'list', '1')
    $rows = @($list.rows) -join '; '
    if ($rows -cmatch "reward id=(\d+)[^;]*$($g.drop)") { return $Matches[1] }
    throw "no $($g.drop) on the floor: $rows"
}
# Pre-state (testing.md rule 2): no dialogue stands between the CLI steps. The boss's
# intro (HecateBossFirstAppearance, on a checkpoint saved before its record) and its outro
# (HecateKillPresentation's PlayTextLines of BossOutroTextLineSets, which the encounter's
# completion waits behind) are shared dialogues that wait for their initiator's Continue
# (D079: no time moves them); the intro starts a moment after the guests appear (run 19).
# Until `$Words` (a trio wait) holds, a playing dialogue is advanced by CLI.
function Advance-Until([string[]]$Words, [int]$Seconds = 90) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        if (Trio (@('wait') + $Words + @('--timeout', '3')) -Soft) { return $true }
        $talk = Trio @('wait', 'talk=playing', '--timeout', '1') -Soft
        $stock = Trio @('wait', 'dialogue=playing', '--timeout', '1') -Soft
        if ($talk -or $stock) {
            $null = Trio @('talk', 'status') -Soft
            foreach ($seat in 1, 2) { $null = Trio @('talk', "$seat", 'advance') -Soft }
        }
    } while ((Get-Date) -lt $deadline)
    $null = Trio @('talk', 'status') -Soft
    return $false
}
function Skip-Dialogue { $null = Advance-Until @('boss', 'stage', '>=', '1', '--unit', $g.boss) }

function Enter-Boss {
    $r = Trio @('reset', $g.cp) -Soft
    if (!$r) {
        Note "checkpoint $($g.cp) missing: reset new $($g.pre) --preset P2, enter $($g.map), save it"
        # Pre-state excludes the boss intro line (testing.md rule 2): Hecate's first appearance
        # (HecateBossFirstAppearance) waits for its talker's Continue and holds BossIntro, so the
        # stock seat's sampler never binds and seat 2's unit never spawns (p5use diagnosis).
        $null = Trio @('reset', 'new', $g.pre, '--preset', 'P2', '--set', 'GameState.TextLinesRecord.HecateBossFirstAppearance=true')
        $null = Trio @('wait', "guests=$($g.pre)", '--timeout', '60')
        $null = Trio @('god', 'all', 'lock')
        $null = Trio @('enter', $g.map)
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Skip-Dialogue
        Wait-Fight $g
        $null = Trio @('checkpoint', 'save', $g.cp)
    } else {
        $null = Trio @('wait', "guests=$($g.map)", '--timeout', '60')
        Skip-Dialogue
        Wait-Fight $g
    }
    $null = Trio @('god', 'all', 'lock')
}

$tag = "perseat-$($Only -join '')"
if (!$NoRecord) { $null = Trio @('record', 'start', $tag) }
try {
    $null = Trio @('godkeep', 'on')
    $null = Trio @('seatctx', 'status')

    if ($Only -contains 'take') {
    # ---- take: one seat's pickup changes only its own wallet ------------------------------------
    Note "`n## take`npre: checkpoint $($g.cp), Hecate killed by CLI (drop on the floor), wallet set 1 $($g.resource) $N, wallet set 2 $($g.resource) $M; action: reward take 1 <drop>"
    Enter-Boss
    $dropId = Kill-Boss
    $null = Trio @('wallet', 'set', '1', $g.resource, "$N")
    $null = Trio @('wallet', 'set', '2', $g.resource, "$M")
    $before = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -eq $N -and (Amount $w 2 $g.resource) -eq $M } 10
    $h1 = Wait-Hud 1 $g.resource $N; $h2 = Wait-Hud 2 $g.resource $M
    $guard1, $guard2 = (Guard 1), (Guard 2)
    $pre = "drop id=$dropId; server seat1 $($g.resource)=$(Amount $before 1 $g.resource) seat2 $($g.resource)=$(Amount $before 2 $g.resource); " +
        "HUD guest1 [$($h1.wallet)] guest2 [$($h2.wallet)]"
    $null = Check ((Amount $before 1 $g.resource) -eq $N -and (Amount $before 2 $g.resource) -eq $M) "take pre: wallets N=$N, M=$M"
    $t = Trio @('reward', 'take', '1', $dropId)
    $after = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -ne $N } 20
    $a1 = Wait-Hud 1 $g.resource ($N + 1); $a2 = Wait-Hud 2 $g.resource $M
    $p1, $p2 = (Puppets 1), (Puppets 2)
    $d1, $d2 = ((Guard 1) - $guard1), ((Guard 2) - $guard2)
    $ok = @((Check ((Amount $after 1 $g.resource) -eq ($N + 1)) "take: server seat 1 $($g.resource) $N -> $(Amount $after 1 $g.resource)"),
        (Check ((Amount $after 2 $g.resource) -eq $M) "take: server seat 2 $($g.resource) stays $M (got $(Amount $after 2 $g.resource))"),
        (Check ($a1.shown -ceq 'true' -and ",$($a1.wallet)," -cmatch ",$($g.resource)=$($N + 1),") "take: guest 1 HUD shows $($g.resource)=$($N + 1) ($($a1.text))"),
        (Check ($a2.shown -ceq 'true' -and ",$($a2.wallet)," -cmatch ",$($g.resource)=$M,") "take: guest 2 HUD shows $($g.resource)=$M ($($a2.text))"),
        (Check ($a1.digest -ceq $after[1].walletDigest -and $a2.digest -ceq $after[2].walletDigest) "take: HUD digests = server wallet digests ($($a1.digest)/$($after[1].walletDigest), $($a2.digest)/$($after[2].walletDigest))"),
        (Check ([int]("0" + $p1) -gt 0 -and [int]("0" + $p2) -gt 0) "take: guests draw puppets ($p1, $p2)"),
        (Check ($d1 -le 0 -and $d2 -le 0) "take: viewGuard errors +$d1 / +$d2")) -notcontains $false
    Row 'take' $pre "reward take 1 $dropId ($($t.header))" ("server seat1 $($g.resource)=$(Amount $after 1 $g.resource) seat2=$(Amount $after 2 $g.resource) inventory=$($after.inventory); " +
        "guest1 walletHud v=$($a1.v) digest=$($a1.digest) [$($a1.wallet)]; guest2 walletHud v=$($a2.v) digest=$($a2.digest) [$($a2.wallet)]; puppets $p1/$p2; viewGuard +$d1/+$d2; $($after.line)") $ok

    }

    if ($Only -contains 'buy') {
        # ---- buy: a world purchase paid by every online seat (phase 2 item 1; D058-2/D061-7) --------
        $item = 'WorldUpgradeToolsShop'; $res = 'PlantFMoly'
        function Hud-Both { return @((Guest-Line 1 'walletHud'), (Guest-Line 2 'walletHud')) }
        function Bought { return (Read-State @("GameState.WorldUpgrades.$item", "GameState.WorldUpgradesAdded.$item")) }
        function Clear-Item { $null = Trio @('state', 'set', "GameState.WorldUpgrades.$item=nil", "GameState.WorldUpgradesAdded.$item=nil") }
        $null = Trio @('reset', 'safe')
        $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '60') -Soft

        Note "`n## buy short`npre: $item not bought, wallet set 1 $res 1, wallet set 2 $res 0; action: buy start 1 $item + buy confirm 2"
        Clear-Item
        $null = Trio @('wallet', 'set', '1', $res, '1'); $null = Trio @('wallet', 'set', '2', $res, '0')
        $w0 = Wait-Wallets { param($w) (Amount $w 1 $res) -eq 1 -and (Amount $w 2 $res) -eq 0 } 10
        $b0 = Bought
        $guard1, $guard2 = (Guard 1), (Guard 2)
        $null = Trio @('buy', 'start', '1', $item)
        $c = Trio @('buy', 'confirm', '2')
        $st = Trio @('buy', 'status')
        $w1 = Wallets; $b1 = Bought
        $h = Hud-Both
        $ok = @((Check ("$($st.rows)" -cmatch 'last=refused item=WorldUpgradeToolsShop by=1 reason=short' -and "$($st.rows)" -cmatch 'shortfall=2:PlantFMoly:0/1') "buy short: refused with the shortfall ($($st.rows))"),
            (Check ((Amount $w1 1 $res) -eq 1 -and (Amount $w1 2 $res) -eq 0) "buy short: nobody paid (seat1 $(Amount $w1 1 $res), seat2 $(Amount $w1 2 $res))"),
            (Check ($b1["GameState.WorldUpgrades.$item"] -cnotmatch 'true') "buy short: $item not bought ($($b1["GameState.WorldUpgrades.$item"]))"),
            (Check ($h[0].digest -ceq $w1[1].walletDigest -and $h[1].digest -ceq $w1[2].walletDigest) "buy short: guest HUDs show their wallets ($($h[0].text) / $($h[1].text))"),
            (Check (((Guard 1) - $guard1) -le 0 -and ((Guard 2) - $guard2) -le 0) "buy short: viewGuard +0")) -notcontains $false
        Row 'buy short' "$item not bought ($($b0["GameState.WorldUpgrades.$item"])); seat1 $res=$(Amount $w0 1 $res) seat2 $res=$(Amount $w0 2 $res)" "buy start 1 $item; buy confirm 2" ("$($st.rows); seat1 $res=$(Amount $w1 1 $res) seat2 $res=$(Amount $w1 2 $res); WorldUpgrades.$item=$($b1["GameState.WorldUpgrades.$item"]); HUD [$($h[0].wallet)] / [$($h[1].wallet)]") $ok

        Note "`n## buy ok`npre: $item not bought, wallet set 1 $res 1, wallet set 2 $res 2; action: buy start 2 $item + buy confirm 1"
        Clear-Item
        $null = Trio @('wallet', 'set', '1', $res, '1'); $null = Trio @('wallet', 'set', '2', $res, '2')
        $w0 = Wait-Wallets { param($w) (Amount $w 1 $res) -eq 1 -and (Amount $w 2 $res) -eq 2 } 10
        $null = Trio @('buy', 'start', '2', $item)
        $null = Trio @('buy', 'confirm', '1')
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        do { $b1 = Bought; if ($b1["GameState.WorldUpgrades.$item"] -cmatch 'true') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
        $st = Trio @('buy', 'status')
        $w1 = Wait-Wallets { param($w) (Amount $w 1 $res) -eq 0 -and (Amount $w 2 $res) -eq 1 } 10
        $b1 = Bought
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        do { $h = Hud-Both; if ($h[0].digest -ceq $w1[1].walletDigest -and $h[1].digest -ceq $w1[2].walletDigest) { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
        $p1, $p2 = (Puppets 1), (Puppets 2)
        $ok = @((Check ("$($st.rows)" -cmatch 'last=done item=WorldUpgradeToolsShop by=2 reason=- paid=1,2') "buy ok: done, paid by 1 and 2 ($($st.rows))"),
            (Check ((Amount $w1 1 $res) -eq 0 -and (Amount $w1 2 $res) -eq 1) "buy ok: each paid the price 1 (seat1 1->$(Amount $w1 1 $res), seat2 2->$(Amount $w1 2 $res))"),
            (Check ($b1["GameState.WorldUpgrades.$item"] -cmatch 'true' -and $b1["GameState.WorldUpgradesAdded.$item"] -cmatch 'true') "buy ok: $item written once in the world"),
            (Check ($h[0].digest -ceq $w1[1].walletDigest -and $h[1].digest -ceq $w1[2].walletDigest) "buy ok: guest HUDs follow ($($h[0].text) / $($h[1].text))"),
            (Check ([int]("0" + $p1) -gt 0 -and [int]("0" + $p2) -gt 0) "buy ok: guests draw puppets ($p1, $p2)"),
            (Check (((Guard 1) - $guard1) -le 0 -and ((Guard 2) - $guard2) -le 0) "buy ok: viewGuard +0")) -notcontains $false
        Row 'buy ok' "$item not bought; seat1 $res=1 seat2 $res=2" "buy start 2 $item; buy confirm 1" ("$($st.rows); seat1 $res=$(Amount $w1 1 $res) seat2 $res=$(Amount $w1 2 $res); WorldUpgrades.$item=$($b1["GameState.WorldUpgrades.$item"]) Added=$($b1["GameState.WorldUpgradesAdded.$item"]); HUD [$($h[0].wallet)] / [$($h[1].wallet)]; puppets $p1/$p2") $ok
    }

    if ($Only -contains 'save') {
        # ---- save: save -> load of the host world while seats are online (phase 3 item 4; D058-4, D060-3) ----
        Note "`n## save`npre: reset safe; wallet set 1 MetaCurrency 11, wallet set 2 MetaCurrency 22, state set --seat 2 GameState.PrimaryWeaponName=WeaponAxe; perseat savewithseats on; action: perseat save, then perseat load"
        $null = Trio @('reset', 'safe')
        $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '60') -Soft
        $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '11'); $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '22')
        $null = Trio @('state', 'set', '--seat', '2', 'GameState.PrimaryWeaponName=WeaponAxe')
        $w0 = Wait-Wallets { param($w) (Amount $w 1 'MetaCurrency') -eq 11 -and (Amount $w 2 'MetaCurrency') -eq 22 } 10
        $null = Trio @('perseat', 'savewithseats', 'on')
        $sv = Trio @('perseat', 'save')
        $ns = Read-State @('GameState.H2TPersonal')
        $null = Trio @('perseat', 'load')
        # the load reloads the saved map; both guests follow, seats bind again
        $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '90') -Soft
        $w1 = Wait-Wallets { param($w) $w[1] -and $w[2] -and $w.line -cmatch 'imported=[1-9]' } 60
        $ns1 = Read-State @('GameState.H2TPersonal')
        $wp = Trio @('state', 'get', '--seat', '2', 'GameState.PrimaryWeaponName')
        $h = @((Guest-Line 1 'walletHud'), (Guest-Line 2 'walletHud'))
        $null = Trio @('perseat', 'savewithseats', 'off')
        $ok = @((Check ("$($sv.header)" -cmatch 'withSeats=1' -and "$($sv.header)" -cmatch 'reason=perseat') "save: written by the save guard with the seats online ($($sv.header))"),
            (Check ($ns['GameState.H2TPersonal'] -ceq 'nil') "save: no namespace left in the live state after the save ($($ns['GameState.H2TPersonal']))"),
            (Check ($w1.line -cmatch 'imported=[1-9]') "load: the players came back from the save ($($w1.line))"),
            (Check ($w1[1].digest -ceq $w0[1].digest -and $w1[2].digest -ceq $w0[2].digest) "load: each seat's partition digest = before the save (seat1 $($w0[1].digest)/$($w1[1].digest), seat2 $($w0[2].digest)/$($w1[2].digest))"),
            (Check ((Amount $w1 1 'MetaCurrency') -eq 11 -and (Amount $w1 2 'MetaCurrency') -eq 22) "load: wallets 11 / 22"),
            (Check ("$($wp.values.'GameState.PrimaryWeaponName')" -ceq 'WeaponAxe') "load: seat 2's weapon choice ($($wp.values.'GameState.PrimaryWeaponName'))"),
            (Check ($ns1['GameState.H2TPersonal'] -ceq 'nil') "load: the namespace is removed from the live state")) -notcontains $false
        Row 'save' "seat1 MetaCurrency=11 digest=$($w0[1].digest); seat2 MetaCurrency=22 weapon=WeaponAxe digest=$($w0[2].digest)" 'perseat save (SaveCheckpoint via the save guard); perseat load (LoadCheckpoint)' ("$($sv.header); after load: seat1 digest=$($w1[1].digest) MetaCurrency=$(Amount $w1 1 'MetaCurrency'); seat2 digest=$($w1[2].digest) MetaCurrency=$(Amount $w1 2 'MetaCurrency') weapon=$($wp.values.'GameState.PrimaryWeaponName'); $($w1.line); HUD [$($h[0].wallet)] / [$($h[1].wallet)]") $ok
    }

    if ($Only -contains 'h2tsave') {
        # ---- h2tsave: the authority's own save (D083): room change -> file; restart -> world and players back ----
        function H2T-Status { $r = Trio @('h2tsave', 'status'); $f = [ordered]@{ raw = "$($r.rows)" }; foreach ($m in [regex]::Matches("$($r.rows)", '(\w+)=(\S*)')) { $f[$m.Groups[1].Value] = $m.Groups[2].Value }; return $f }
        function H2T-Digests { $r = Trio @('h2tsave', 'digests'); $d = @{ world = $null; players = @{} }; foreach ($row in @($r.rows)) { if ($row -cmatch '\Aworld=(\S+)') { $d.world = $Matches[1] } elseif ($row -cmatch '\Aplayer (\S+)=(\S+)') { $d.players[$Matches[1]] = $Matches[2] } }; return $d }
        $iso = Join-Path $Out 'isolation'
        New-Item -ItemType Directory -Force -Path $iso | Out-Null
        & python "$Repo\tools\trace\isolation.py" snapshot "$iso\before.json" before | Out-Null

        Note "`n## h2tsave write`npre: reset safe; wallets 11 / 22; seat 1 ZeusWeaponBoon, seat 2 ApolloWeaponBoon; world upgrades WorldUpgradeToolsShop, WorldUpgradeGarden; action: trio enter F_Combat01 (stock LeaveRoom -> RequestSave)"
        $null = Trio @('reset', 'safe')
        $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '60') -Soft
        $null = Trio @('wallet', 'set', '1', 'MetaCurrency', '11'); $null = Trio @('wallet', 'set', '2', 'MetaCurrency', '22')
        $null = Trio @('trait', '1', 'add', 'ZeusWeaponBoon', 'Rare') -Soft; $null = Trio @('trait', '2', 'add', 'ApolloWeaponBoon', 'Rare') -Soft
        foreach ($u in 'WorldUpgradeToolsShop', 'WorldUpgradeGarden') {
            $null = Trio @('state', 'set', "GameState.WorldUpgradesViewed.$u=true", "GameState.WorldUpgradesAdded.$u=true", "GameState.WorldUpgrades.$u=true")
        }
        $s0 = H2T-Status
        $null = Trio @('enter', 'F_Combat01')
        $null = Trio @('wait', 'guests=F_Combat01', '--timeout', '60') -Soft
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        do { $s1 = H2T-Status; if ([int]("0" + ($s1.saves -replace '\D', '')) -gt [int]("0" + ($s0.saves -replace '\D', ''))) { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
        $d1 = H2T-Digests
        $savedPlayers = @{}
        foreach ($pair in ("$($s1.players)" -split ',')) { if ($pair -cmatch '\A([^:]+):(\S+)\z') { $savedPlayers[$Matches[1]] = $Matches[2] } }
        $ok = @((Check ($s1.error -ceq 'none' -and $s1.map -ceq 'F_Combat01' -and $s1.seq -cmatch '\A\d+\z') "h2tsave write: saved at the room change (seq=$($s1.seq) map=$($s1.map) bytes=$($s1.bytes) error=$($s1.error))"),
            # at the save moment (the world moves on as soon as the next room loads): the file's
            # digests = the authority's live state computed the other way (live seat values)
            (Check ($s1.world -ceq $s1.liveWorld) "h2tsave write: the file's world digest = the authority's at the save ($($s1.world)/$($s1.liveWorld))"),
            (Check ($savedPlayers.Count -ge 2 -and "$($s1.players)" -ceq "$($s1.livePlayers)") "h2tsave write: the file's player digests = the authority's at the save ($($s1.players) / $($s1.livePlayers))"),
            (Check ("$($s1.dir)" -cnotmatch '(?i)saved_games') "h2tsave write: the save directory is in the package ($($s1.dir))"),
            # a seat nobody has named yet plays as a placeholder "seat<n>" and is never saved (Personal.isPlaceholder)
            (Check (@($savedPlayers.Keys | Where-Object { $_ -cmatch '\Aseat\d+\z' }).Count -eq 0) "h2tsave write: no placeholder player in the save ($($s1.players))")) -notcontains $false
        Row 'h2tsave write' 'reset safe; wallets 11/22; seat 1 ZeusWeaponBoon, seat 2 ApolloWeaponBoon; WorldUpgradeToolsShop, WorldUpgradeGarden' 'trio enter F_Combat01 (stock LeaveRoom -> RequestSave)' ("$($s1.raw); digests now world=$($d1.world) players=$(($d1.players.GetEnumerator() | ForEach-Object { "$($_.Key):$($_.Value)" }) -join ',')") $ok

        Note "`n## h2tsave restore`npre: the save above; action: trio stop + trio recover (the authority restarts with a fresh /DirectLoad world)"
        $null = Trio @('stop')
        $null = Trio @('recover')
        $null = Trio @('wait', 'guests=F_Reprieve01', '--timeout', '120') -Soft
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        do { $s2 = H2T-Status; if ($s2.restore -cne '-') { break }; Start-Sleep -Milliseconds 250 } while ([DateTime]::UtcNow -lt $deadline)
        $d2 = H2T-Digests
        $w2 = Wallets
        & python "$Repo\tools\trace\isolation.py" snapshot "$iso\after.json" after | Out-Null
        $cmp = (& python "$Repo\tools\trace\isolation.py" compare "$iso\before.json" "$iso\after.json" 2>&1 | Out-String)
        $isoCode = $LASTEXITCODE
        $ok = @((Check ($s2.restore -ceq 'restored' -and $s2.restoreSeq -ceq $s1.seq) "h2tsave restore: restored from the save (restore=$($s2.restore) from=$($s2.restoreFrom) seq=$($s2.restoreSeq), saved seq=$($s1.seq))"),
            (Check ($s2.restoreWorld -ceq $s1.world -and $s2.restoreSavedWorld -ceq $s1.world) "h2tsave restore: the restored world's digest = the save's ($($s2.restoreWorld)/$($s1.world))"),
            (Check (@($savedPlayers.Keys | Where-Object { $savedPlayers[$_] -cne $d2.players[$_] }).Count -eq 0) "h2tsave restore: every player's digest = the save's"),
            (Check (@($d2.players.Keys | Where-Object { $_ -cmatch '\Aseat\d+\z' }).Count -eq 0) "h2tsave restore: no placeholder player after the restart ($(($d2.players.Keys | Sort-Object) -join ','))"),
            (Check ((Amount $w2 1 'MetaCurrency') -eq 11 -and (Amount $w2 2 'MetaCurrency') -eq 22) "h2tsave restore: wallets 11 / 22"),
            (Check ($isoCode -eq 0) "isolation compare: the real save directory unchanged (exit $isoCode)")) -notcontains $false
        Row 'h2tsave restore' "save seq=$($s1.seq) world=$($s1.world)" 'trio stop; trio recover' ("$($s2.raw); digests world=$($d2.world) players=$(($d2.players.GetEnumerator() | ForEach-Object { "$($_.Key):$($_.Value)" }) -join ','); wallets $(Amount $w2 1 'MetaCurrency')/$(Amount $w2 2 'MetaCurrency'); isolation compare exit=$isoCode") $ok
    }

    if ($Drop) {
        # ---- drop: the boss material, one per seat (D058-3, needs p5use per-seat pickups) ------
        Note "`n## drop`npre: checkpoint $($g.cp), Hecate at her last stage, both wallets read; action: boss kill; then each seat takes its share"
        Enter-Boss
        $w0 = Wallets
        $id = Kill-Boss
        $null = Trio @('reward', 'take', '1', $id)
        $null = Trio @('reward', 'take', '2', $id) -Soft
        $w1 = Wait-Wallets { param($w) (Amount $w 1 $g.resource) -gt (Amount $w0 1 $g.resource) -and (Amount $w 2 $g.resource) -gt (Amount $w0 2 $g.resource) } 20
        $ok = @((Check ((Amount $w1 1 $g.resource) -eq (Amount $w0 1 $g.resource) + 1) "drop: seat 1 +1"),
            (Check ((Amount $w1 2 $g.resource) -eq (Amount $w0 2 $g.resource) + 1) "drop: seat 2 +1")) -notcontains $false
        Row 'drop' "seat1 $(Amount $w0 1 $g.resource) seat2 $(Amount $w0 2 $g.resource)" 'boss kill; reward take 1/2' "seat1 $(Amount $w1 1 $g.resource) seat2 $(Amount $w1 2 $g.resource)" $ok
    }
} finally {
    Save-Rows
    $null = Trio @('godkeep', 'off') -Soft
    if (!$NoRecord) { $rec = Trio @('record', 'stop') -Soft; Note "record: $($rec | ConvertTo-Json -Compress -Depth 4)" }
}
Note "`nfailures: $($script:failures.Count)"
if ($script:failures.Count) { exit 1 }
