# 用法: pwsh -File .\tools\aggregate-analysis.ps1 —— 只读 data\cn-v4.txt，纯计算不提权，不写系统任何状态
# 聚合潜力分析 v2：用 [long] + 位运算，先做单元校验再跑全量
$ErrorActionPreference = 'Stop'

function To-Cidrs {
    param([long]$Start, [long]$End)
    $out = [System.Collections.Generic.List[string]]::new()
    $cur = $Start
    while ($cur -le $End) {
        # 起点对齐的最大块：lowest set bit 决定 size
        $maxByAlign = if ($cur -eq 0) { 4294967296L } else { $cur -band (-bnot ($cur - 1)) }
        $remain = $End - $cur + 1
        $size = $maxByAlign
        while ($size -gt $remain) { $size = $size -shr 1 }
        # IPAddress::new([long]) 按网络字节序解释，直接传会把 1.1.6.0（16844288）打成 0.6.1.1；手工拆成 4 个大端字节
        $oct = [byte[]]@((($cur -shr 24) -band 255), (($cur -shr 16) -band 255), (($cur -shr 8) -band 255), ($cur -band 255))
        $out.Add(('{0}/{1}' -f ([System.Net.IPAddress]::new($oct).ToString()), (32 - [int][Math]::Log($size, 2))))
        $cur += $size
    }
    $out
}

# ---- 单元校验 ----
$t1 = To-Cidrs 16844288 16844799     # 1.1.6.0 - 1.1.7.255 应为 1 条 /23
$t2 = To-Cidrs 16844288 16844800     # 多 1 个地址，应为 2 条
$t3 = To-Cidrs 0 4294967295          # 全网，应为 1 条 /0
Write-Host ("单元1: {0}" -f ($t1 -join ','))
Write-Host ("单元2: {0}" -f ($t2 -join ','))
Write-Host ("单元3: {0}" -f ($t3 -join ','))
if ($t1.Count -ne 1 -or $t3.Count -ne 1) { throw '分解函数校验失败，停止' }

$f = Join-Path (Split-Path -Parent $PSScriptRoot) 'data\cn-v4.txt'
$rows = foreach ($x in (Get-Content $f | Where-Object { $_ -match '/' })) {
    $p = $x -split '/'
    $len = [int]$p[1]
    $ip = [System.Net.IPAddress]::Parse($p[0]).GetAddressBytes(); [Array]::Reverse($ip)
    $s = [long]$ip[0] -bor ([long]$ip[1] -shl 8) -bor ([long]$ip[2] -shl 16) -bor ([long]$ip[3] -shl 24)
    [pscustomobject]@{ S = $s; E = $s + [long][Math]::Pow(2, 32 - $len) - 1; Len = $len }
}
$rows = $rows | Sort-Object S
$total = ($rows | Measure-Object -Property E -Sum).Sum   # 仅用于 sanity，不精确
$cov0 = [long]0; foreach ($r in $rows) { $cov0 += ($r.E - $r.S + 1) }
Write-Host ("原始: {0} 条，覆盖 {1:N0} 个地址" -f $rows.Count, $cov0)

foreach ($K in @(0, 256, 1024, 4096, 16384, 65536)) {
    $merged = [System.Collections.Generic.List[object]]::new()
    $cs = $rows[0].S; $ce = $rows[0].E
    for ($i = 1; $i -lt $rows.Count; $i++) {
        $r = $rows[$i]
        if (($r.S - $ce - 1) -le $K) { if ($r.E -gt $ce) { $ce = $r.E } }
        else { $merged.Add(@($cs, $ce)); $cs = $r.S; $ce = $r.E }
    }
    $merged.Add(@($cs, $ce))
    $count = 0; $cov = [long]0
    foreach ($m in $merged) { $count += (To-Cidrs $m[0] $m[1]).Count; $cov += ($m[1] - $m[0] + 1) }
    $waste = $cov - $cov0
    Write-Host ("K={0,-6} 段 {1,-5} -> CIDR {2,-5} 条（{3,6:P1}）  额外覆盖 {4,12:N0}（误伤 {5:P3}）" -f `
        $K, $merged.Count, $count, ($count / $rows.Count), $waste, ($waste / $cov0))
}
