<#
.SYNOPSIS
    拉取并压缩「中国大陆 IP 段」，生成 data\cn-ipv4.txt / data\cn-ipv6.txt。

.DESCRIPTION
    只做三件事：拉取上游 CIDR 文本 -> 区间合并（相邻/重叠段合并）-> 分解成最少 CIDR。
    无第三方依赖，不需要 Python。输出纯文本，便于 diff 与人工核对。
    数值运算统一用 BigInteger，IPv4/IPv6 共用一套代码，避免 32 位溢出。

.PARAMETER Source
    只刷新指定族：v4 / v6 / both（默认 both）。

.EXAMPLE
    pwsh -File .\tools\update-cn-list.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('v4', 'v6', 'both')]
    [string]$Source = 'both'
)

$ErrorActionPreference = 'Stop'
$root    = Split-Path -Parent $PSScriptRoot
$dataDir = Join-Path $root 'data'
New-Item -ItemType Directory -Path $dataDir -Force | Out-Null

$sources = @{
    v4 = @(
        'https://ispip.clang.cn/all_cn.txt',
        'https://raw.githubusercontent.com/17mon/china_ip_list/master/china_ip_list.txt'
    )
    v6 = @(
        'https://ispip.clang.cn/all_cn_ipv6.txt'
    )
}

function Get-CidrLines {
    param([string[]]$Urls)
    foreach ($u in $Urls) {
        try {
            Write-Host "  fetch $u"
            $r = Invoke-WebRequest -Uri $u -TimeoutSec 40 -UseBasicParsing
            $lines = @(($r.Content -split "`r?`n") | ForEach-Object { $_.Trim() } |
                Where-Object { $_ -match '^[0-9a-fA-F:.]+/\d{1,3}$' })
            if ($lines.Count -gt 100) {
                Write-Host ("  got {0} lines" -f $lines.Count)
                return @{ Url = $u; Lines = $lines }
            }
            Write-Host ("  skip, too few lines ({0})" -f $lines.Count)
        } catch {
            Write-Host ("  fail: {0}" -f $_.Exception.Message)
        }
    }
    throw '所有上游源都失败，保留现有 data 文件不动。'
}

# ---------------- 数值 <-> 地址 ----------------
function ConvertTo-Number {
    param([string]$Address)
    $bytes = [System.Net.IPAddress]::Parse($Address).GetAddressBytes()
    [Array]::Reverse($bytes)                                  # 小端 -> 数值
    [System.Numerics.BigInteger]::new([byte[]]($bytes + [byte]0))
}

function ConvertFrom-Number {
    param($Value, [int]$Bytes)
    $le    = ([System.Numerics.BigInteger]$Value).ToByteArray()
    $full  = New-Object byte[] $Bytes
    [Array]::Copy($le, $full, [Math]::Min($le.Length, $Bytes))
    [Array]::Reverse($full)
    ([System.Net.IPAddress]::new($full)).ToString()
}

function Get-SortKey {
    <# 16 字节大端十六进制串：字典序 == 数值序，供 Sort-Object 使用 #>
    param($Value)
    $be = ([System.Numerics.BigInteger]$Value).ToByteArray()
    $full = New-Object byte[] 16
    [Array]::Copy($be, $full, [Math]::Min($be.Length, 16))
    [Array]::Reverse($full)
    (-join ($full | ForEach-Object { $_.ToString('x2') }))
}

# ---------------- 合并 & 拆分 ----------------
function Merge-Ranges {
    param([object[]]$Ranges)
    $sorted = @($Ranges | Sort-Object -Property SortKey)
    $out    = [System.Collections.Generic.List[object]]::new()
    $cs = $null; $ce = $null
    foreach ($r in $sorted) {
        if ($null -eq $cs) { $cs = $r.Start; $ce = $r.End; continue }
        if ($r.Start -le ($ce + 1)) {
            if ($r.End -gt $ce) { $ce = $r.End }
        } else {
            $out.Add([pscustomobject]@{ Start = $cs; End = $ce; SortKey = (Get-SortKey $cs) })
            $cs = $r.Start; $ce = $r.End
        }
    }
    if ($null -ne $cs) { $out.Add([pscustomobject]@{ Start = $cs; End = $ce; SortKey = (Get-SortKey $cs) }) }
    $out
}

function Get-BitLength {
    <# BigInteger 的有效位数（不含符号位）。
       BigInteger.GetBitLength() 是 .NET 5+ 才有的，Windows PowerShell 5.1（.NET Framework 4.x）
       没有这个方法，所以用「取最高非零字节再数位」的写法自己实现，5.1 / 7 通用。 #>
    param([System.Numerics.BigInteger]$Value)
    if ($Value.Sign -le 0) { return 0 }
    $bytes = $Value.ToByteArray()          # 小端序，末尾可能有 0x00 填充
    for ($i = $bytes.Length - 1; $i -ge 0; $i--) {
        if ($bytes[$i] -ne 0) {
            $n = 0
            $b = [int]$bytes[$i]
            while ($b -gt 0) { $n++; $b = $b -shr 1 }
            return ($i * 8) + $n
        }
    }
    return 0
}

function Split-Into-Cidrs {
    <# [Start,End] 按 2 的幂对齐拆成最少 CIDR #>
    param($StartValue, $EndValue, [int]$Bits)
    $s = [System.Numerics.BigInteger]$StartValue
    $e = [System.Numerics.BigInteger]$EndValue
    $out = [System.Collections.Generic.List[object]]::new()
    while ($s -le $e) {
        $alignBits = if ($s -eq 0) { $Bits } else { (Get-BitLength ($s -band (-$s))) - 1 }
        $remain    = $e - $s + 1
        $fitBits   = (Get-BitLength $remain) - 1
        $sizeBits  = [Math]::Min([int]$alignBits, [int]$fitBits)
        $prefix    = $Bits - $sizeBits
        $out.Add([pscustomobject]@{
            Text    = ('{0}/{1}' -f (ConvertFrom-Number $s ($Bits / 8)), $prefix)
            SortKey = (Get-SortKey $s)
        })
        $s = $s + [System.Numerics.BigInteger]::Pow(2, $sizeBits)
    }
    $out
}

function New-Range {
    param($StartValue, $PrefixLen, [int]$Bits)
    $size = [System.Numerics.BigInteger]::Pow(2, $Bits - $PrefixLen)
    [pscustomobject]@{
        Start   = [System.Numerics.BigInteger]$StartValue
        End     = [System.Numerics.BigInteger]$StartValue + $size - 1
        SortKey = (Get-SortKey $StartValue)
    }
}

function Build-Family {
    param([string]$Family)

    $isV6 = ($Family -eq 'v6')
    $bits = if ($isV6) { 128 } else { 32 }
    $fetch = Get-CidrLines -Urls $sources[$Family]

    $ranges = [System.Collections.Generic.List[object]]::new()
    foreach ($line in $fetch.Lines) {
        $p = $line -split '/'
        if ($isV6 -ne ($p[0] -match ':')) { continue }
        $len = [int]$p[1]
        if ($len -gt $bits) { continue }
        $ranges.Add((New-Range (ConvertTo-Number $p[0]) $len $bits))
    }
    if ($ranges.Count -eq 0) { throw "上游没有解析出任何 $Family 前缀" }

    $merged = @(Merge-Ranges $ranges.ToArray())

    $cidrs = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $merged) { foreach ($c in (Split-Into-Cidrs $r.Start $r.End $bits)) { $cidrs.Add($c) } }

    # 保留段排除：本机/内网/回环/组播/CGNAT（tailnet 用的 100.64/10 在这里挡掉）
    $excludeText = if ($isV6) {
        @('::/128', '::1/128', 'fc00::/7', 'fe80::/10', 'ff00::/8')
    } else {
        @('0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16',
          '172.16.0.0/12', '192.0.0.0/24', '192.168.0.0/16', '224.0.0.0/4', '240.0.0.0/4')
    }
    $excl = foreach ($x in $excludeText) {
        $p = $x -split '/'
        New-Range (ConvertTo-Number $p[0]) ([int]$p[1]) $bits
    }

    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($c in $cidrs) {
        $p = $c.Text -split '/'
        $r = New-Range (ConvertTo-Number $p[0]) ([int]$p[1]) $bits
        $overlap = $false
        foreach ($x in $excl) { if (-not ($r.End -lt $x.Start -or $r.Start -gt $x.End)) { $overlap = $true; break } }
        if (-not $overlap) { $kept.Add($c) }
    }

    $ordered = @($kept | Sort-Object -Property SortKey)
    $outFile = Join-Path $dataDir ("cn-{0}.txt" -f $Family)
    Set-Content -LiteralPath $outFile -Value ($ordered.Text) -Encoding ascii

    [pscustomobject]@{
        family    = $Family
        source    = $fetch.Url
        rawLines  = $fetch.Lines.Count
        merged    = $merged.Count
        cidrs     = $ordered.Count
        file      = "data/cn-$Family.txt"     # 相对路径：meta.json 要入库，不写本机绝对路径
        fetchedAt = (Get-Date).ToString('o')
    }
}

$stats = @()
if ($Source -in 'v4', 'both') { Write-Host '[v4]'; $stats += Build-Family 'v4' }
if ($Source -in 'v6', 'both') { Write-Host '[v6]'; $stats += Build-Family 'v6' }

[pscustomobject]@{
    generatedAt = (Get-Date).ToString('o')
    families    = $stats
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $dataDir 'meta.json') -Encoding utf8

$stats | ForEach-Object { '{0}: {1} 条 -> 合并 {2} 段 -> {3} 条 CIDR  -> {4}' -f $_.family, $_.rawLines, $_.merged, $_.cidrs, $_.file }
