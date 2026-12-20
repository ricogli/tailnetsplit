<#
.SYNOPSIS
    生成 data\wechat-extra-v4.txt：微信系域名国内解析实际返回、但未被 cn-v4 覆盖的 /24。

.DESCRIPTION
    目标不是「所有腾讯 IP 走国内」，而是公众号/视频号/抓网页不被风控：
    微信系域名解析出的 IP 必须走国内家宽。腾讯云 43 段等多为境外主体注册，
    按注册地生成的 cn-v4 天然不收，整段补会误伤境外地域服务；
    这里只收微信系域名实际解析用到的 /24。

    用国内解析器（默认 223.5.5.5）多轮采样取并集（DNS 答案会轮换），
    剔除 0.0.0.1 占位，按 CIDR 数值包含关系比对 data\cn-v4.txt，
    未覆盖的取 /24 写入 data\wechat-extra-v4.txt。setup/apply 写入时自动合并。

    建议在国内直连（或已 setup+dns-domestic）状态下跑；可重跑刷新。
#>
[CmdletBinding()]
param(
    [string]$Resolver = '223.5.5.5',
    [int]$Rounds = 5
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$cnFile = Join-Path $root 'data\cn-v4.txt'
$outFile = Join-Path $root 'data\wechat-extra-v4.txt'

$domains = @('mp.weixin.qq.com', 'weixin.qq.com', 'res.wx.qq.com', 'channels.weixin.qq.com',
             'ima.qq.com', 'servicewechat.com', 'wechat.com')

function ConvertTo-IpInt([string]$Ip) {
    $b = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    [uint64](([uint64]$b[0] -shl 24) -bor ([uint64]$b[1] -shl 16) -bor ([uint64]$b[2] -shl 8) -bor [uint64]$b[3])
}

# cn-v4 覆盖区间（数值）
$cnRanges = @()
foreach ($line in (Get-Content -LiteralPath $cnFile)) {
    $line = $line.Trim()
    if ($line -notmatch '^(\d+\.\d+\.\d+\.\d+)/(\d{1,2})$') { continue }
    $base = ConvertTo-IpInt $Matches[1]
    $len = [int]$Matches[2]
    $mask = if ($len -eq 0) { [uint64]0 } else { [uint64](([uint64]4294967295 -shl (32 - $len)) -band [uint64]4294967295) }
    $cnRanges += , @([uint64]($base -band $mask), [uint64]($base -bor ([uint64]4294967295 -bxor $mask)))
}
function Test-Covered([uint64]$IpInt) {
    foreach ($r in $cnRanges) { if ($IpInt -ge $r[0] -and $IpInt -le $r[1]) { return $true } }
    return $false
}

$seen = @{}
foreach ($d in $domains) {
    $ips = @{}
    foreach ($round in 1..$Rounds) {
        foreach ($rec in @(Resolve-DnsName -Name $d -Type A -Server $Resolver -DnsOnly -ErrorAction SilentlyContinue)) {
            if ($rec.IPAddress -match '^\d+\.\d+\.\d+\.\d+$' -and $rec.IPAddress -ne '0.0.0.1') { $ips[$rec.IPAddress] = $true }
        }
        if ($round -lt $Rounds) { Start-Sleep -Milliseconds 500 }
    }
    Write-Host ("{0} 解析 {1} 个 IP" -f $d, $ips.Count)
    foreach ($ip in $ips.Keys) { $seen[$ip] = $true }
}

$extra = @{}
foreach ($ip in $seen.Keys) {
    if (-not (Test-Covered (ConvertTo-IpInt $ip))) {
        $o = $ip.Split('.')
        $extra[('{0}.{1}.{2}.0/24' -f $o[0], $o[1], $o[2])] = $true
    }
}
$sorted = @($extra.Keys | Sort-Object { ConvertTo-IpInt ($_.Split('/')[0]) })

$header = @(
    '# 微信系补充路由：国内解析微信系域名实际返回、未被 cn-v4 覆盖的 /24'
    '# 生成：tools\update-wechat-extra.ps1（国内解析器多轮采样并集，可重跑刷新）'
    ('# 生成时间：{0}，解析器 {1}，采样 {2} 轮，微信系解析 IP 共 {3} 个' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Resolver, $Rounds, $seen.Count)
)
Set-Content -LiteralPath $outFile -Value ($header + $sorted) -Encoding utf8
Write-Host ("已写 {0}：{1} 条 /24" -f $outFile, $sorted.Count)
