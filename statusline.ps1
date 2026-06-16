# Claude Code statusline (PowerShell port of statusline.sh)
# stdin: Claude Code が渡す JSON
# stdout: 1行のステータスライン（ANSI 色付き）
#
# Cache countdown is estimated from transcript_path mtime because Claude Code's
# statusLine JSON does not expose a cache expiry timestamp. If you want the
# countdown to keep moving while idle, add refreshInterval to settings.json:
# "statusLine": { "type": "command", "command": "...", "refreshInterval": 30 }
# The default estimate is 5 minutes. Set CC_CACHE_TTL=3600 when your main
# Claude subscription session uses the automatic one-hour prompt-cache TTL.

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

# ---- stdin から JSON を取得 ----
$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) { exit 0 }
try {
    $j = $raw | ConvertFrom-Json -ErrorAction Stop
} catch {
    exit 1
}

# nullable プロパティを安全に辿るヘルパ
function Get-Prop($obj, [string[]]$path, $default = $null) {
    $cur = $obj
    foreach ($p in $path) {
        if ($null -eq $cur) { return $default }
        $cur = $cur.PSObject.Properties[$p]
        if ($null -eq $cur) { return $default }
        $cur = $cur.Value
    }
    if ($null -eq $cur) { return $default }
    $cur
}

$model  = [string](Get-Prop $j @('model','display_name') '')
$cwd    = [string](Get-Prop $j @('workspace','current_dir') (Get-Prop $j @('cwd') ''))
$wt     = [string](Get-Prop $j @('workspace','git_worktree') '')
$tpath  = [string](Get-Prop $j @('transcript_path') '')
$ctxPct = Get-Prop $j @('context_window','used_percentage') $null
$curIn  = [int64](Get-Prop $j @('context_window','current_usage','input_tokens') 0)
$curCC  = [int64](Get-Prop $j @('context_window','current_usage','cache_creation_input_tokens') 0)
$curCR  = [int64](Get-Prop $j @('context_window','current_usage','cache_read_input_tokens') 0)
$ctxIn  = [int64](Get-Prop $j @('context_window','total_input_tokens') 0)
$r5p    = Get-Prop $j @('rate_limits','five_hour','used_percentage') $null
$r5r    = Get-Prop $j @('rate_limits','five_hour','resets_at') $null
$r7p    = Get-Prop $j @('rate_limits','seven_day','used_percentage') $null
$r7r    = Get-Prop $j @('rate_limits','seven_day','resets_at') $null
$style  = [string](Get-Prop $j @('output_style','name') '')
$cost   = Get-Prop $j @('cost','total_cost_usd') $null
$durMs  = [int64](Get-Prop $j @('cost','total_duration_ms') 0)
$la     = [int64](Get-Prop $j @('cost','total_lines_added') 0)
$lr     = [int64](Get-Prop $j @('cost','total_lines_removed') 0)

# ---- 現在セッションの effort ----
$effort = [string](Get-Prop $j @('effort','level') '')

# ---- Git ブランチ ----
$branch = ''
if ($cwd -and (Test-Path -LiteralPath $cwd)) {
    $b = & git -C $cwd symbolic-ref --quiet --short HEAD 2>$null
    if (-not $b) { $b = & git -C $cwd rev-parse --short HEAD 2>$null }
    if ($b) { $branch = ($b | Select-Object -First 1).ToString().Trim() }
}

# ---- ANSI ----
$ESC  = [char]27
$C0   = "$ESC[0m"
$GRY  = "$ESC[90m"
$GRN  = "$ESC[32m"
$YEL  = "$ESC[33m"
$RED  = "$ESC[31m"
$BLU  = "$ESC[34m"
$BBLU = "$ESC[94m"
$BCYN = "$ESC[96m"

function PctColor([double]$p) {
    if ($p -ge 80) { return $RED }
    elseif ($p -ge 60) { return $YEL }
    return ''
}

function EffortColor([string]$e) {
    switch ($e) {
        'max'   { $BCYN; break }
        'xhigh' { $BBLU; break }
        'high'  { $BLU;  break }
        default { '' }
    }
}

function FmtK($n) {
    if ($null -eq $n) { return '0' }
    [string][int][math]::Round([double]$n / 1000, [MidpointRounding]::AwayFromZero)
}

function FmtDuration([int64]$ms) {
    if ($ms -le 0) { return '' }
    $sec = [int64]([math]::Floor($ms / 1000.0))
    if ($sec -lt 60) { return '<1m' }
    $h = [int64]([math]::Floor($sec / 3600.0))
    $m = [int64]([math]::Floor(($sec % 3600) / 60.0))
    if ($h -gt 0) { return "${h}h${m}m" }
    return "${m}m"
}

function Get-PositiveIntEnv([string]$name, [int]$default) {
    $raw = [Environment]::GetEnvironmentVariable($name)
    $parsed = 0
    if ([int]::TryParse($raw, [ref]$parsed) -and $parsed -gt 0) { return $parsed }
    return $default
}

function RenderBar([int]$filled, [int]$width, [string]$color) {
    if ($filled -gt $width) { $filled = $width }
    if ($filled -lt 0)      { $filled = 0 }
    $empty = $width - $filled
    $bar = ('█' * $filled) + ('░' * $empty)
    if ($color) { return "$color$bar$C0" }
    return $bar
}

$BAR_W = Get-PositiveIntEnv 'CC_BAR_WIDTH' 8

$parts = [System.Collections.Generic.List[string]]::new()

# ブランチ（先頭）
if ($branch) {
    $bdisp = if ($wt) { "$branch@$wt" } else { $branch }
    [void]$parts.Add($bdisp)
}

# モデル + effort
if ($model) {
    $mblock = $model
    if ($effort) {
        $ec = EffortColor $effort
        $mblock = if ($ec) { "$mblock $ec$effort$C0" } else { "$mblock $effort" }
    }
    [void]$parts.Add($mblock)
}

# ctx 使用量: "ctx 20%(39k) ██░░░░░░"
if ($null -ne $ctxPct -and "$ctxPct" -ne '') {
    $used = if ($ctxIn -gt 0) { $ctxIn } else { $curIn + $curCC + $curCR }
    $uk = FmtK $used
    $ctxNum = [double]$ctxPct
    $col = PctColor $ctxNum
    $ctxInt = [int][math]::Floor($ctxNum)
    $filled = [int][math]::Floor($ctxInt * $BAR_W / 100.0)
    $bar = RenderBar $filled $BAR_W $col
    if ($col) {
        [void]$parts.Add("ctx $col${ctxInt}%(${uk}k)$C0 $bar")
    } else {
        [void]$parts.Add("ctx ${ctxInt}%(${uk}k) $bar")
    }
}

# prompt cache カウントダウン
if ($tpath -and (Test-Path -LiteralPath $tpath)) {
    if ($curCC -gt 0 -or $curCR -gt 0) {
        $mtime = [int64]([DateTimeOffset]((Get-Item -LiteralPath $tpath).LastWriteTimeUtc)).ToUnixTimeSeconds()
        $ttl   = Get-PositiveIntEnv 'CC_CACHE_TTL' 300
        $exp   = $mtime + $ttl
        $now   = [DateTimeOffset]::Now.ToUnixTimeSeconds()
        $rem   = [int64]($exp - $now)
        $redThr = [int]([math]::Floor($ttl / 5.0))
        $yelThr = [int]([math]::Floor($ttl * 3 / 5.0))
        $emoji = if ($curCR -gt 0) { '⚡' } else { '❄️ ' }
        if ($rem -gt 0) {
            $col = if ($rem -lt $redThr) { $RED }
                   elseif ($rem -lt $yelThr) { $YEL }
                   else { $GRN }
            $mm = [int64]([math]::Floor($rem / 60.0))
            $timeStr = if ($mm -gt 0) { "${mm}m" } else { '<1m' }
            $cf = [int][math]::Floor($rem * $BAR_W / [double]$ttl)
            $cb = RenderBar $cf $BAR_W $col
            [void]$parts.Add("$col$emoji$timeStr$C0 $cb")
        } else {
            [void]$parts.Add("${GRY}expired$C0")
        }
    }
}

# レートリミット
$limitParts = [System.Collections.Generic.List[string]]::new()
foreach ($limit in @(
    @{ Label = '5h'; Pct = $r5p; Reset = $r5r },
    @{ Label = '7d'; Pct = $r7p; Reset = $r7r }
)) {
    if ($null -eq $limit.Pct -or "$($limit.Pct)" -eq '') { continue }
    $limNum = [double]$limit.Pct
    $limInt = [int][math]::Floor($limNum)
    $limStr = "$($limit.Label):${limInt}%"
    if ($limit.Reset) {
        $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
        $rem = [int64]$limit.Reset - $now
        if ($rem -gt 0) {
            $h = [int64]([math]::Floor($rem / 3600.0))
            $m = [int64]([math]::Floor(($rem % 3600) / 60.0))
            $limStr = "$limStr(${h}h${m}m)"
        }
    }
    $col = PctColor $limNum
    if ($col) {
        [void]$limitParts.Add("$col$limStr$C0")
    } else {
        [void]$limitParts.Add($limStr)
    }
}
if ($limitParts.Count -gt 0) { [void]$parts.Add(($limitParts -join ' ')) }

# セッション累計コスト + 経過時間
if ($null -ne $cost -or $durMs -gt 0) {
    $block = 'sess'
    if ($null -ne $cost) {
        $cstr = ([double]$cost).ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
        $block = "$block `$${cstr}"
    }
    $dstr = FmtDuration $durMs
    if ($dstr) {
        $block = "$block $dstr"
    }
    [void]$parts.Add($block)
}

# 行数差分
if ($la -ne 0 -or $lr -ne 0) {
    [void]$parts.Add("$GRN+$la$C0/$RED-$lr$C0")
}

# output style
if ($style) { [void]$parts.Add($style) }

# ---- 結合 ----
$sep = "$GRY | $C0"
[Console]::Out.Write(($parts -join $sep))
