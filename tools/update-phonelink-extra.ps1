<#
.SYNOPSIS
    采样 Phone Link（手机连接）进程的活跃 TCP 连接，生成 / 增量维护
    data\phonelink-extra-v4.txt 与 data\phonelink-extra-v6.txt。

.DESCRIPTION
    背景：Windows「手机连接」的 CrossDeviceService 并不走局域网 —— 它连的是微软云端
    （Azure 的 20.x / 13.x 段）。开着 Tailscale exit node、又没有把这几段拉直时，
    这些连接整条走隧道，于是即使手机与电脑在同一 Wi-Fi 下，Phone Link 仍显示
    Disconnected（手机端 App Split Tunneling 排除了 Link to Windows 也没用，
    因为走隧道的根本不是局域网流量）。

    本脚本把这些进程实际连过的对端收成 /24（IPv6 取 /32，与微信系生成器同一粒度口径），
    由 setup -IncludePhoneLink / apply -IncludePhoneLink 才并入国内清单。

    这两点决定了它只能是补充清单，不能进主清单：
      - 20.189.170.0/24、13.107.6.0/24 属微软 / Azure 公共网段，同段里可能还有别的微软服务；
      - 清单是某一时刻的连接快照，微软换段就过期。

    采集口径：
      - 进程：PhoneExperienceHost / CrossDeviceService / YourPhoneAppProxyHost（可用 -ProcessName 覆盖）；
      - 连接：Established TCP，排除回环、未分配地址、内网（含 Tailscale 的 100.64/10 与 ULA）、
        链路本地；已被 cn-v4 / cn-v6 覆盖的地址不再进补充清单（否则同一前缀会在主清单和
        补充清单里各记一遍，status 两个口径都算它）。

    默认增量合并：与现有清单取并集，不会因为「这次只连了一条」把以前采到的有效段抹掉；
    要全量重采用 -Replace。

    .ps1 规范：UTF-8 BOM + LF，PowerShell 5.1 / 7 双引擎可用。

.NOTES
    快照，不是权威清单：微软换段后会漏。症状是 verify 里 Phone Link 断言又冒出
    「走 Tailscale」—— 重跑本脚本，确认新段之后再 apply。新段不要手工并进 cn-v4。
#>
[CmdletBinding()]
param(
    [string[]]$ProcessName = @('PhoneExperienceHost', 'CrossDeviceService', 'YourPhoneAppProxyHost'),
    # 全量重采：忽略现有清单，只用本次采样结果覆盖
    [switch]$Replace
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$out4 = Join-Path $root 'data\phonelink-extra-v4.txt'
$out6 = Join-Path $root 'data\phonelink-extra-v6.txt'
$cn4 = Join-Path $root 'data\cn-v4.txt'
$cn6 = Join-Path $root 'data\cn-v6.txt'

function Write-Utf8Bom([string]$Path, [string[]]$Lines) {
    # WriteAllLines 的平台默认换行是 CRLF，与仓库 eol=lf 的约定冲突，所以显式拼 LF。
    [System.IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $true))
}

function Read-Prefixes([string]$Path, [string]$Pattern) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    @(Get-Content -LiteralPath $Path | ForEach-Object { $_.Trim() } | Where-Object { $_ -match $Pattern } | Select-Object -Unique)
}

function Test-LocalAddress([string]$Ip) {
    # 内网 / Tailscale（CGNAT 100.64/10）/ 回环 / 链路本地 / ULA 一律不收：
    # 这些对端本来就走物理网卡，写进清单只会把路由表加脏。
    if ($Ip -match '^(10\.|127\.|0\.|255\.|169\.254\.|192\.168\.)') { return $true }
    if ($Ip -match '^172\.(1[6-9]|2\d|3[01])\.') { return $true }          # 172.16/12
    if ($Ip -match '^100\.(6[4-9]|7\d|8\d|9\d|1[01]\d|12[0-7])\.') { return $true }  # 100.64/10
    if ($Ip -eq '::1' -or $Ip -eq '::') { return $true }
    if ($Ip -match '^fe[89ab]') { return $true }                          # fe80::/10 链路本地
    if ($Ip -match '^f[cd]') { return $true }                             # fc00::/7 唯一本地
    return $false
}

# ---------- 与主清单去重：已被 cn-v4 / cn-v6 覆盖的地址不再进补充清单 ----------
function ConvertTo-IpInt([string]$Ip) {
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    [uint64](([uint64]$b[0] -shl 24) -bor ([uint64]$b[1] -shl 16) -bor ([uint64]$b[2] -shl 8) -bor [uint64]$b[3])
}

function ConvertTo-IpBig([string]$Ip) {
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    [Array]::Reverse($b)
    [System.Numerics.BigInteger]::new([byte[]]($b + [byte]0))
}

$v4Ranges = @()
if (Test-Path -LiteralPath $cn4) {
    foreach ($line in (Get-Content -LiteralPath $cn4)) {
        $line = $line.Trim()
        if ($line -notmatch '^(\d+\.\d+\.\d+\.\d+)/(\d{1,2})$') { continue }
        $base = ConvertTo-IpInt $Matches[1]
        $len = [int]$Matches[2]
        $mask = if ($len -eq 0) { [uint64]0 } else { [uint64](([uint64]4294967295 -shl (32 - $len)) -band [uint64]4294967295) }
        $v4Ranges += , @([uint64]($base -band $mask), [uint64]($base -bor ([uint64]4294967295 -bxor $mask)))
    }
}
function Test-CoveredV4([uint64]$IpInt) {
    foreach ($r in $v4Ranges) { if ($IpInt -ge $r[0] -and $IpInt -le $r[1]) { return $true } }
    return $false
}

$v6Max = ([System.Numerics.BigInteger]::Pow(2, 128) - 1)
$v6Ranges = @()
if (Test-Path -LiteralPath $cn6) {
    foreach ($line in (Get-Content -LiteralPath $cn6)) {
        $line = $line.Trim()
        if ($line -notmatch '^([0-9a-fA-F:]+)/(\d{1,3})$') { continue }
        $base = ConvertTo-IpBig $Matches[1]
        $len = [int]$Matches[2]
        if ($len -le 0) { continue }
        $mask = ([System.Numerics.BigInteger]::Pow(2, $len) - 1) -shl (128 - $len)
        $v6Ranges += , @(($base -band $mask), ($base -bor ($v6Max -bxor $mask)))
    }
}
function Test-CoveredV6([System.Numerics.BigInteger]$IpBig) {
    foreach ($r in $v6Ranges) { if ($IpBig -ge $r[0] -and $IpBig -le $r[1]) { return $true } }
    return $false
}

function ConvertTo-V6Prefix([string]$Ip, [int]$Len = 32) {
    # IPv6 取 /32（一个组织的分配粒度）：/64 不够稳 —— 同一个进程会在同一大块里换不同 /64。
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    $start = [int][Math]::Floor($Len / 8)
    for ($i = $start; $i -lt 16; $i++) { $b[$i] = 0 }
    '{0}/{1}' -f ([System.Net.IPAddress]::new($b)).ToString(), $Len
}

# ---------- 采样 ----------
$procs = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
if ($procs.Count -eq 0) {
    Write-Host ("没找到目标进程（{0}）。打开「手机连接」并连上手机后再跑；清单未改动。" -f ($ProcessName -join ' / '))
    exit 0
}

$pidMap = @{}
foreach ($p in $procs) { $pidMap[[int]$p.Id] = $p.ProcessName }

$conns = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
    Where-Object { $pidMap.ContainsKey([int]$_.OwningProcess) })
$remotes = @{}
foreach ($c in $conns) {
    $addr = $c.RemoteAddress
    if ([string]::IsNullOrWhiteSpace($addr)) { continue }
    $addr = ($addr -split '%')[0]
    if (Test-LocalAddress $addr) { continue }
    $remotes[$addr] = $pidMap[[int]$c.OwningProcess]
}

Write-Host ("进程 {0} 个（{1}），Established 连接 {2} 条，去重对端 {3} 个" -f `
    $procs.Count, (($procs | ForEach-Object { $_.ProcessName } | Sort-Object -Unique) -join ' / '), $conns.Count, $remotes.Count)

$new4 = @{}
$new6 = @{}
$skipped = @()
foreach ($addr in ($remotes.Keys | Sort-Object)) {
    if ($addr -match '^\d+\.\d+\.\d+\.\d+$') {
        if (Test-CoveredV4 (ConvertTo-IpInt $addr)) { $skipped += ('{0}（已在 cn-v4 内）' -f $addr); continue }
        $o = $addr.Split('.')
        $new4[('{0}.{1}.{2}.0/24' -f $o[0], $o[1], $o[2])] = $true
    } elseif ($addr -match ':') {
        if (Test-CoveredV6 (ConvertTo-IpBig $addr)) { $skipped += ('{0}（已在 cn-v6 内）' -f $addr); continue }
        $new6[(ConvertTo-V6Prefix $addr 32)] = $true
    }
}
foreach ($x in $skipped) { Write-Host ("  跳过 {0}" -f $x) -ForegroundColor DarkGray }

# ---------- 合并 ----------
$known4 = if ($Replace) { @() } else { Read-Prefixes $out4 '^[0-9.]+/\d{1,3}$' }
$known6 = if ($Replace) { @() } else { Read-Prefixes $out6 '^[0-9a-fA-F:.]+/\d{1,3}$' }

$final4 = @(@($known4) + @($new4.Keys) | Where-Object { $_ } | Select-Object -Unique | Sort-Object { ConvertTo-IpInt ($_.Split('/')[0]) })
$final6 = @(@($known6) + @($new6.Keys) | Where-Object { $_ } | Select-Object -Unique | Sort-Object { ConvertTo-IpBig ($_.Split('/')[0]) })
# 「采样到 N 条」与「清单真多了 N 条」不是一回事：同一条段可能早就在清单里。
$added4 = @($final4 | Where-Object { $known4 -notcontains $_ }).Count
$added6 = @($final6 | Where-Object { $known6 -notcontains $_ }).Count

$stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$mode = if ($Replace) { '全量重采' } else { '增量合并' }
$note = '（按进程活跃 TCP 连接采样，默认增量合并；微软会换段，清单会过期 —— 重跑本脚本再 apply 即可刷新）'

Write-Utf8Bom $out4 (@(
    '# Phone Link（手机连接）补充路由（IPv4）：进程实际连到、但未被 cn-v4 覆盖的微软云端 /24'
    ('# 生成：tools\update-phonelink-extra.ps1 {0}' -f $note)
    ('# 生成时间：{0}，模式 {1}，进程 {2} 个，去重对端 {3} 个，本次采样 {4} 条（清单新增 {5} 条）' -f $stamp, $mode, $procs.Count, $remotes.Count, $new4.Count, $added4)
    '# 风险：其中 20.189.170.0/24、13.107.6.0/24 等属微软 / Azure 公共网段，同段里可能还有别的微软服务，'
    '#       所以只进本文件、永不并入主 cn-v4，且只由默认关闭的 -IncludePhoneLink 才并入'
    '# 初始段来源：13.107.6.0/24、20.189.170.0/24 经实测在物理网卡上可达（当时开着 exit node，连接整条走 Tailscale）；其余为采样所得'
) + $final4)

Write-Utf8Bom $out6 (@(
    '# Phone Link（手机连接）补充路由（IPv6）：进程实际连到、但未被 cn-v6 覆盖的微软云端 /32'
    ('# 生成：tools\update-phonelink-extra.ps1 {0}' -f $note)
    ('# 生成时间：{0}，模式 {1}，进程 {2} 个，去重对端 {3} 个，本次采样 {4} 条（清单新增 {5} 条）' -f $stamp, $mode, $procs.Count, $remotes.Count, $new6.Count, $added6)
    '# 空清单 = -IncludePhoneLink 不并入任何 IPv6 段（这不影响 IPv4 那部分）'
    '# 格式：每行一个 CIDR，注释行以 # 开头'
) + $final6)

Write-Host ''
Write-Host ("已写 {0}：{1} 条 /24（本次采样 {2} 条，清单新增 {3} 条）" -f $out4, $final4.Count, $new4.Count, $added4)
Write-Host ("已写 {0}：{1} 条 /32（本次采样 {2} 条，清单新增 {3} 条）" -f $out6, $final6.Count, $new6.Count, $added6)
Write-Host '下一步：verify 看 Phone Link 的实际连接是否走物理网卡；清单有新增时执行一次 apply 写入。'
