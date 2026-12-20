<#
.SYNOPSIS
    生成 data\wechat-extra-v4.txt 与 data\wechat-extra-v6.txt：
    微信系域名实际解析到、但未被 cn-v4 / cn-v6 覆盖的网段。

.DESCRIPTION
    目标不是「所有腾讯 IP 走国内」，而是公众号抓取 / 消息收发 / 图片视频不被风控：
    微信系域名解析出的地址必须从国内家宽出去，微信才认为你在境内。

    腾讯云 43.x / 129.226.x / 203.205.x 多为境外主体注册，按注册地生成的
    cn-v4 天然不收；整段补又会误伤同段里别的境外服务。这里只收微信系域名
    实际解析用到的 /24（IPv4）与 /32（IPv6）。

    域名清单在 data\wechat-domains.txt，与 verify 的微信断言共用同一份，
    避免两处各写一套导致漂移。

    用国内解析器（默认 223.5.5.5）多轮采样取并集（DNS 答案会轮换，单轮会漏），
    剔除 0.0.0.1 占位，按 CIDR 数值包含关系比对 cn-v4 / cn-v6，
    未覆盖的写入补充清单。setup / apply / remove 会自动合并。

    建议在国内直连（或已 setup + dns-domestic）状态下跑；可重跑刷新。

.NOTES
    这是快照，不是权威清单：微信会换 IP，清单会过期。症状是 verify 里
    「走 Tailscale」又冒出来 —— 重跑本脚本再 apply 即可。
#>
[CmdletBinding()]
param(
    [string]$Resolver = '223.5.5.5',
    [int]$Rounds = 3
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$domainFile = Join-Path $root 'data\wechat-domains.txt'
$out4 = Join-Path $root 'data\wechat-extra-v4.txt'
$out6 = Join-Path $root 'data\wechat-extra-v6.txt'

if (-not (Test-Path -LiteralPath $domainFile)) { throw "缺少域名清单 $domainFile" }

$domains = @(Get-Content -LiteralPath $domainFile |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and $_ -notmatch '^#' })

function Write-Utf8Bom([string]$Path, [string[]]$Lines) {
    [System.IO.File]::WriteAllLines($Path, $Lines, (New-Object System.Text.UTF8Encoding $true))
}

# ---------- IPv4 ----------
function ConvertTo-IpInt([string]$Ip) {
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    [uint64](([uint64]$b[0] -shl 24) -bor ([uint64]$b[1] -shl 16) -bor ([uint64]$b[2] -shl 8) -bor [uint64]$b[3])
}

$v4Ranges = @()
foreach ($line in (Get-Content -LiteralPath (Join-Path $root 'data\cn-v4.txt'))) {
    $line = $line.Trim()
    if ($line -notmatch '^(\d+\.\d+\.\d+\.\d+)/(\d{1,2})$') { continue }
    $base = ConvertTo-IpInt $Matches[1]
    $len = [int]$Matches[2]
    $mask = if ($len -eq 0) { [uint64]0 } else { [uint64](([uint64]4294967295 -shl (32 - $len)) -band [uint64]4294967295) }
    $v4Ranges += , @([uint64]($base -band $mask), [uint64]($base -bor ([uint64]4294967295 -bxor $mask)))
}
function Test-CoveredV4([uint64]$IpInt) {
    foreach ($r in $v4Ranges) { if ($IpInt -ge $r[0] -and $IpInt -le $r[1]) { return $true } }
    return $false
}

# ---------- IPv6 ----------
function ConvertTo-IpBig([string]$Ip) {
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    [Array]::Reverse($b)
    [System.Numerics.BigInteger]::new([byte[]]($b + [byte]0))
}
$v6Max = ([System.Numerics.BigInteger]::Pow(2, 128) - 1)
$v6Ranges = @()
foreach ($line in (Get-Content -LiteralPath (Join-Path $root 'data\cn-v6.txt'))) {
    $line = $line.Trim()
    if ($line -notmatch '^([0-9a-fA-F:]+)/(\d{1,3})$') { continue }
    $base = ConvertTo-IpBig $Matches[1]
    $len = [int]$Matches[2]
    $mask = ([System.Numerics.BigInteger]::Pow(2, $len) - 1) -shl (128 - $len)
    $v6Ranges += , @(($base -band $mask), ($base -bor ($v6Max -bxor $mask)))
}
function Test-CoveredV6([System.Numerics.BigInteger]$IpBig) {
    foreach ($r in $v6Ranges) { if ($IpBig -ge $r[0] -and $IpBig -le $r[1]) { return $true } }
    return $false
}
function ConvertTo-V6Prefix([string]$Ip, [int]$Len = 32) {
    # 只保留前 $Len 位。IPv6 不能像 IPv4 那样切 /24：实测微信同一个域名/同一个进程
    # 会在同一大块里换不同 /64（240d:c010:12b:4:: vs 240d:c010:164:1::），/64 清单必然漏。
    # 取 /32（一个组织的分配粒度）既稳又不会很宽。
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    $start = [int][Math]::Floor($Len / 8)
    for ($i = $start; $i -lt 16; $i++) { $b[$i] = 0 }
    '{0}/{1}' -f ([System.Net.IPAddress]::new($b)).ToString(), $Len
}

# ---------- 采样 ----------
$set4 = @{}
$set6 = @{}
foreach ($d in $domains) {
    $a = @{}
    $aaaa = @{}
    foreach ($round in 1..$Rounds) {
        foreach ($rec in @(Resolve-DnsName -Name $d -Type A -Server $Resolver -DnsOnly -ErrorAction SilentlyContinue)) {
            if ($rec.IPAddress -match '^\d+\.\d+\.\d+\.\d+$' -and $rec.IPAddress -ne '0.0.0.1') { $a[$rec.IPAddress] = $true }
        }
        foreach ($rec in @(Resolve-DnsName -Name $d -Type AAAA -Server $Resolver -DnsOnly -ErrorAction SilentlyContinue)) {
            if ($rec.IPAddress -match ':' -and $rec.IPAddress -ne '::') { $aaaa[$rec.IPAddress] = $true }
        }
        if ($round -lt $Rounds) { Start-Sleep -Milliseconds 400 }
    }
    Write-Host ("{0,-26} A {1,2} 个 / AAAA {2,2} 个" -f $d, $a.Count, $aaaa.Count)
    foreach ($ip in $a.Keys) { $set4[$ip] = $true }
    foreach ($ip in $aaaa.Keys) { $set6[$ip] = $true }
}

# ---------- 差集取前缀 ----------
$extra4 = @{}
foreach ($ip in $set4.Keys) {
    if (Test-CoveredV4 (ConvertTo-IpInt $ip)) { continue }
    $o = $ip.Split('.')
    $extra4[('{0}.{1}.{2}.0/24' -f $o[0], $o[1], $o[2])] = $true
}
$sorted4 = @($extra4.Keys | Sort-Object { ConvertTo-IpInt ($_.Split('/')[0]) })

$extra6 = @{}
foreach ($ip in $set6.Keys) {
    if (Test-CoveredV6 (ConvertTo-IpBig $ip)) { continue }
    $extra6[(ConvertTo-V6Prefix $ip 32)] = $true
}
$sorted6 = @($extra6.Keys | Sort-Object { ConvertTo-IpBig ($_.Split('/')[0]) })

$stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$note = '（国内解析器多轮采样并集；微信会换 IP，清单会过期 —— 重跑本脚本再 apply 即可刷新）'

Write-Utf8Bom $out4 (@(
    '# 微信系补充路由（IPv4）：微信系域名实际解析到、但未被 cn-v4 覆盖的 /24'
    ('# 生成：tools\update-wechat-extra.ps1 {0}' -f $note)
    ('# 生成时间：{0}，解析器 {1}，采样 {2} 轮，解析到 {3} 个 IPv4 地址' -f $stamp, $Resolver, $Rounds, $set4.Count)
) + $sorted4)

Write-Utf8Bom $out6 (@(
    '# 微信系补充路由（IPv6）：微信系域名实际解析到、但未被 cn-v6 覆盖的 /32'
    ('# 生成：tools\update-wechat-extra.ps1 {0}' -f $note)
    ('# 生成时间：{0}，解析器 {1}，采样 {2} 轮，解析到 {3} 个 IPv6 地址' -f $stamp, $Resolver, $Rounds, $set6.Count)
) + $sorted6)

Write-Host ''
Write-Host ("已写 {0}：{1} 条 /24（解析到 {2} 个 IPv4，已覆盖 {3} 个）" -f $out4, $sorted4.Count, $set4.Count, ($set4.Count - @($set4.Keys | Where-Object { Test-CoveredV4 (ConvertTo-IpInt $_) }).Count))
Write-Host ("已写 {0}：{1} 条 /32（解析到 {2} 个 IPv6，已覆盖 {3} 个）" -f $out6, $sorted6.Count, $set6.Count, ($set6.Count - @($set6.Keys | Where-Object { Test-CoveredV6 (ConvertTo-IpBig $_) }).Count))
