#Requires -Version 5.1
<#
.SYNOPSIS
    TailnetSplit —— 在 Windows 上使用 Tailscale exit node 时，让中国大陆目的地走本地物理链路。

.DESCRIPTION
    原理：Tailscale 的 exit node 在 Windows 上安装 0.0.0.0/0 与 ::/0（下一跳 100.100.100.100），
    并按最长前缀匹配生效。本工具把 data\cn-v4.txt / cn-v6.txt 里的国内前缀以「更长的前缀 + 物理网关」
    写入路由表，国内目的地命中更具体的路由，直接走本地网关；其余流量继续走 exit node。

    注意：Tailscale 在启用 exit node 时会同时开启 wireguard-windows 的 killswitch
    （WFP 层拦截一切非隧道接口的出站），此时单纯加路由会被拦掉（WSAEACCES 10013）。
    需要配套的 Tailscale 补丁（patches\），或用 -Action unlock 临时解锁。

.PARAMETER Action
    status        查看当前状态（无需管理员）
    apply         写入国内直连路由（需管理员）
    remove        移除本工具写入的路由（需管理员）
    watch         常驻守护：网络/出口变化时自动重算（需管理员）
    verify        抽样验证分流是否生效（无需管理员）
    unlock        临时关掉 killswitch（结束 tailscaled 的 /firewall 子进程，需管理员）
    lock          重启 Tailscale 服务恢复 killswitch（需管理员）
    task-install  注册开机自启的守护计划任务（需管理员）
    task-remove   删除该计划任务（需管理员）

.EXAMPLE
    pwsh -File .\tailnetsplit.ps1 status
    pwsh -File .\tailnetsplit.ps1 apply
    pwsh -File .\tailnetsplit.ps1 watch
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'apply', 'remove', 'watch', 'verify', 'on', 'off', 'panic',
                 'unlock', 'lock', 'dns-domestic', 'dns-restore', 'task-install', 'task-remove')]
    [string]$Action = 'status',

    # 只打印计划，不修改系统
    [switch]$DryRun,

    # 即使检测到 killswitch 仍然写路由（默认会拒绝）
    [switch]$Force,

    # watch 轮询间隔（秒）
    [int]$IntervalSeconds = 30,

    # watch 模式下自动结束 killswitch 子进程（未打补丁时才有意义）
    [switch]$AutoUnlock,

    # off/panic 时顺带重启 Tailscale 服务，把 killswitch 一并恢复
    [switch]$RestoreTailscale,

    # 显式指定走哪块物理网卡（多网卡/自动识别选错时用；名字同 Get-NetAdapter 的 Name）
    [string]$UplinkAlias,

    # dns-domestic 使用的国内解析器
    [string[]]$DnsServers = @('223.5.5.5', '119.29.29.29'),

    # 内部用：标记已提权
    [switch]$Elevated
)

$ErrorActionPreference = 'Stop'
$script:Root      = $PSScriptRoot
$script:DataDir   = Join-Path $Root 'data'
$script:StateDir  = Join-Path $Root 'state'
$script:StateFile = Join-Path $StateDir 'state.json'
$script:PauseFile = Join-Path $StateDir 'PAUSED'
$script:LogFile   = Join-Path $StateDir 'tailnetsplit.log'
$script:V4File    = Join-Path $DataDir 'cn-v4.txt'
$script:V6File    = Join-Path $DataDir 'cn-v6.txt'

New-Item -ItemType Directory -Path $StateDir -Force | Out-Null

# ---------------------------------------------------------------- 基础工具

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding utf8 -ErrorAction SilentlyContinue
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-Paused {
    <# 总开关：state\PAUSED 存在 == 已停用。watch 空转、apply 拒绝，直到 on #>
    Test-Path -LiteralPath $script:PauseFile
}

function Set-Pause {
    param([bool]$Paused, [string]$Reason = '')
    if ($Paused) {
        [pscustomobject]@{ at = (Get-Date).ToString('o'); reason = $Reason } |
            ConvertTo-Json | Set-Content -LiteralPath $script:PauseFile -Encoding utf8
    } else {
        Remove-Item -LiteralPath $script:PauseFile -Force -ErrorAction SilentlyContinue
    }
}

function Format-NextHop {
    <# 路由表里的 IPv6 下一跳可能带 zone id（fe80::1%17），比较前统一去掉并小写 #>
    param([string]$NextHop)
    if ([string]::IsNullOrWhiteSpace($NextHop)) { return '' }
    (($NextHop -split '%')[0]).ToLowerInvariant()
}

function Assert-Admin {
    param([string]$Why)
    if (Test-Admin) { return }
    if ($DryRun) { Write-Log "需要管理员才能$Why；当前是 DryRun，仅打印计划。" 'WARN'; return }
    Write-Log "需要管理员权限才能$Why，正在请求提权…" 'WARN'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
                 '-Action', $Action, '-Elevated')
    if ($DryRun)          { $argList += '-DryRun' }
    if ($Force)           { $argList += '-Force' }
    if ($AutoUnlock)      { $argList += '-AutoUnlock' }
    if ($RestoreTailscale){ $argList += '-RestoreTailscale' }
    if ($UplinkAlias)     { $argList += @('-UplinkAlias', "`"$UplinkAlias`"") }
    if ($DnsServers)      { $argList += @('-DnsServers', ($DnsServers -join ',')) }
    $argList += @('-IntervalSeconds', $IntervalSeconds)
    Start-Process -FilePath (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList $argList | Out-Null
    exit
}

# ---------------------------------------------------------------- 拓扑探测

# 虚拟/VPN/TUN 网卡的关键字（出现在网卡名或描述里就排除）。别人的机器上常见：
# Hyper-V/WSL 的 vEthernet、WireGuard 的 Wintun、OpenVPN 的 TAP、Clash/mihomo 的 TUN、
# ZeroTier/Nebula/Hamachi、各家商业 VPN 的 WAN Miniport。
$script:VirtualKeywords = 'Tunnel|Tailscale|vEthernet|Hyper-V|Wintun|TAP-|TAP-Windows|WireGuard|OpenVPN|AnyConnect|Fortinet|GlobalProtect|ZeroTier|Nebula|Hamachi|Clash|Mihomo|Singbox|sing-box|Loopback|Bluetooth|WAN Miniport|Virtual|VMware|VirtualBox|Npcap'

# Get-NetAdapter -Physical 在这台机器上要 4 秒，所以缓存；网卡热插拔时按需刷新。
$script:PhysIfCache = @{ Set = $null; At = [datetime]::MinValue }

function Get-PhysicalIfIndexSet {
    param([switch]$Refresh)
    if (-not $Refresh -and $null -ne $script:PhysIfCache.Set -and
        ((Get-Date) - $script:PhysIfCache.At).TotalMinutes -lt 5) {
        return $script:PhysIfCache.Set
    }
    try {
        $set = @(Get-NetAdapter -Physical -ErrorAction Stop |
                 Where-Object { $_.Status -eq 'Up' } |
                 ForEach-Object { [int]$_.ifIndex })
        $script:PhysIfCache = @{ Set = $set; At = (Get-Date) }
        return $set
    } catch {
        # 没有 NetAdapter 模块（老系统/裁剪系统）时返回 $null，退化为纯关键字过滤
        $script:PhysIfCache = @{ Set = $null; At = (Get-Date) }
        return $null
    }
}

function Test-VirtualNic {
    param($Nic)
    if ($Nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel) { return $true }
    if ($Nic.Name -match $script:VirtualKeywords) { return $true }
    if ($Nic.Description -match $script:VirtualKeywords) { return $true }
    return $false
}

function New-UplinkCandidate {
    param($Nic, [string]$Family)
    $af = if ($Family -eq 'IPv4') { [System.Net.Sockets.AddressFamily]::InterNetwork } else { [System.Net.Sockets.AddressFamily]::InterNetworkV6 }
    try { $props = $Nic.GetIPProperties() } catch { return $null }
    $gw = $props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq $af } | Select-Object -First 1
    if (-not $gw) { return $null }
    $gwText = ($gw.Address.ToString() -split '%')[0]      # IPv6 zone id 去掉，netsh 里用 interface= 指定
    # Clash/mihomo 一类 TUN 的假网关，写进去只会黑洞
    if ($gwText -like '198.18.*' -or $gwText -like '198.19.*') { return $null }
    try {
        $idx = if ($Family -eq 'IPv4') { $props.GetIPv4Properties().Index } else { $props.GetIPv6Properties().Index }
    } catch { return $null }
    if ($null -eq $idx) { return $null }
    $ifm = (Get-NetIPInterface -InterfaceIndex $idx -AddressFamily $Family -ErrorAction SilentlyContinue).InterfaceMetric
    if ($null -eq $ifm) { $ifm = 9999 }
    [pscustomobject]@{
        IfIndex     = [int]$idx
        Alias       = $Nic.Name
        NextHop     = $gwText
        RouteMetric = 0
        IfMetric    = [int]$ifm
        Total       = [int]$ifm
    }
}

function Get-Uplink {
    <# 找「真正的物理上行」。
       判据优先级：用户显式指定 > 物理网卡集合(Get-NetAdapter -Physical) > 关键字排除；
       再要求「有该族网关」且总度量最小。用 .NET 枚举（毫秒级），watch 才不会被 WMI 拖慢。 #>
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4', [string]$ForceAlias = $UplinkAlias)

    $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up }

    if ($ForceAlias) {
        $hit = $nics | Where-Object { $_.Name -eq $ForceAlias } | Select-Object -First 1
        if (-not $hit) { throw "找不到名为 '$ForceAlias' 的活动网卡（可用 Get-NetAdapter 查看）" }
        $c = New-UplinkCandidate $hit $Family
        if (-not $c) { throw "网卡 '$ForceAlias' 上没有 $Family 网关，无法作为上行" }
        return $c
    }

    $phys = Get-PhysicalIfIndexSet
    $cands = foreach ($ni in $nics) {
        if (Test-VirtualNic $ni) { continue }
        $c = New-UplinkCandidate $ni $Family
        if (-not $c) { continue }
        if ($null -ne $phys -and $phys.Count -gt 0 -and ($phys -notcontains $c.IfIndex)) {
            # 物理集合里没有它 → 是没被关键字覆盖的虚拟网卡，跳过
            continue
        }
        $c
    }
    $cands | Sort-Object Total | Select-Object -First 1
}

function Get-TailscaleState {
    $out = [ordered]@{ Running = $false; ExitNodeId = ''; ExitNodeName = ''; ExitNodeIp = ''; ExitNodeOn = $false; DnsOn = $false }
    try {
        $j = & tailscale status --json 2>$null | ConvertFrom-Json
        $out.Running = ($j.BackendState -eq 'Running')
        if ($j.ExitNodeStatus) {
            $out.ExitNodeOn = $true
            $out.ExitNodeId = $j.ExitNodeStatus.ID
            $ip = ($j.ExitNodeStatus.TailscaleIPs | Select-Object -First 1) -replace '/.*$'
            $out.ExitNodeIp = $ip
            # JSON 对象的键是节点 ID，需要走 PSObject.Properties 取值
            $peer = $j.Peer.PSObject.Properties.Value | Where-Object { $_.ID -eq $j.ExitNodeStatus.ID } | Select-Object -First 1
            $out.ExitNodeName = if ($peer) { ($peer.DNSName -replace '\.$', '') } else { $ip }
        }
        $prefs = & tailscale debug prefs 2>$null | ConvertFrom-Json
        $out.DnsOn = [bool]$prefs.CorpDNS
    } catch { }
    [pscustomobject]$out
}

function Get-KillswitchProcess {
    <# 未打补丁时，tailscaled 会拉起 `tailscaled.exe /firewall <tunGUID>` 子进程执行 WFP 拦截 #>
    $procs = Get-CimInstance Win32_Process -Filter "Name='tailscaled.exe'" -ErrorAction SilentlyContinue
    if (-not $procs) { return @() }
    $procs | Where-Object { $_.CommandLine -and $_.CommandLine -match '/firewall' }
}

function Test-OneTarget {
    param([string]$Source, [string]$Target, [int]$Port, [int]$TimeoutMs)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $msg = $null
    try {
        $ep = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($Source), 0)
        $c  = [System.Net.Sockets.TcpClient]::new($ep)
        $iar = $c.BeginConnect($Target, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $c.EndConnect($iar); $r = 'ok' }
        else { $r = 'timeout' }
        $c.Close()
    } catch {
        $inner = $_.Exception.InnerException
        $msg = if ($inner) { $inner.Message } else { $_.Exception.Message }
        $denied = ($inner -is [System.Net.Sockets.SocketException] -and $inner.SocketErrorCode -eq 'AccessDenied') -or
                  ($msg -match 'forbidden|access permissions|禁止')
        $r = if ($denied) { 'blocked' } else { 'error' }
    }
    [pscustomobject]@{
        State  = $r
        Detail = if ($msg) { $msg } else { '{0}ms => {1}:{2}' -f $sw.ElapsedMilliseconds, $Target, $Port }
        Target = $Target
    }
}

function Test-EgressBypass {
    <# 真正的判据：用上行网卡源地址直连外网 443。
       被 killswitch 拦掉时立刻 WSAEACCES(10013)（与目的地无关）；通了说明物理链路可用。
       目标可换：国内探针挂了（timeout）就换海外探针，判据只看 blocked。 #>
    param($Uplink, [string[]]$Targets = @('223.5.5.5', '1.1.1.1'), [int]$Port = 443, [int]$TimeoutMs = 4000)
    if (-not $Uplink) { return [pscustomobject]@{ State = 'unknown'; Detail = '没有可用上行网卡'; Source = '' } }
    $src = (Get-NetIPAddress -InterfaceIndex $Uplink.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    if (-not $src) { return [pscustomobject]@{ State = 'unknown'; Detail = '上行网卡没有 IPv4 地址'; Source = '' } }

    $first = $null
    foreach ($t in $Targets) {
        $one = Test-OneTarget -Source $src -Target $t -Port $Port -TimeoutMs $TimeoutMs
        if ($one.State -eq 'blocked') { return [pscustomobject]@{ State = 'blocked'; Detail = $one.Detail; Source = $src } }
        if (-not $first) { $first = $one }
        if ($one.State -eq 'ok') { return [pscustomobject]@{ State = 'ok'; Detail = $one.Detail; Source = $src } }
    }
    [pscustomobject]@{ State = $first.State; Detail = $first.Detail; Source = $src }
}

# ---------------------------------------------------------------- 路由读写

function Get-CnPrefixes {
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')
    $file = if ($Family -eq 'IPv4') { $script:V4File } else { $script:V6File }
    if (-not (Test-Path -LiteralPath $file)) { throw "缺少数据文件 $file，先跑 tools\update-cn-list.ps1" }
    Get-Content -LiteralPath $file | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9a-fA-F:.]+/\d{1,3}$' }
}

function Get-RouteTable {
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')
    $table = @{}
    foreach ($r in (Get-NetRoute -AddressFamily $Family -ErrorAction SilentlyContinue)) {
        $table[$r.DestinationPrefix] = $r
    }
    $table
}

function Invoke-NetshRoutes {
    <# 一次性批量执行，避免 6000 次进程启动 #>
    param([string[]]$Commands)
    if (-not $Commands -or $Commands.Count -eq 0) { return }
    $tmp = Join-Path $env:TEMP ("tailnetsplit-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $tmp -Value $Commands -Encoding ascii
        # netsh 的输出是本地化的，不解析文本，成败以路由表复查为准
        & netsh.exe -f $tmp 2>&1 | Out-Null
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function New-StateSignature {
    <# 拓扑/配置指纹，变化即重算 #>
    param($V4, $V6, $Ts)
    $h = ''
    if (Test-Path -LiteralPath $script:V4File) { $h += (Get-Item $script:V4File).LastWriteTimeUtc.Ticks }
    if (Test-Path -LiteralPath $script:V6File) { $h += (Get-Item $script:V6File).LastWriteTimeUtc.Ticks }
    $v4i = if ($V4) { $V4.IfIndex } else { 'none' }
    $v4h = if ($V4) { Format-NextHop $V4.NextHop } else { 'none' }
    $v6i = if ($V6) { $V6.IfIndex } else { 'none' }
    $v6h = if ($V6) { Format-NextHop $V6.NextHop } else { 'none' }
    '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f `
        $v4i, $v4h, $v6i, $v6h, $Ts.ExitNodeId, [int]$Ts.ExitNodeOn, $h, (Get-Date).Date.Ticks
}

function Invoke-Apply {
    param([switch]$Quiet)

    $ts = Get-TailscaleState
    $v4 = Get-Uplink IPv4
    $v6 = Get-Uplink IPv6

    if (-not $v4) { throw '找不到物理上行网卡（有默认路由、且不是 Tailscale/虚拟网卡）' }

    if (Test-Paused) {
        throw '总开关处于 off（state\PAUSED），apply 已拒绝。要重新启用请先跑 tailnetsplit.ps1 on。'
    }

    # 写之前先确认这块网卡确实是当前 IPv4 默认路由的持有者，否则写进去就是黑洞（下面复用已读到的整表，不额外查）
    if (-not (Test-Connection -ComputerName $v4.NextHop -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
        Write-Log ("注意：ping 不通网关 {0}（ICMP 可能被禁）。若写完后国内全黑，先跑 off。" -f $v4.NextHop) 'WARN'
    }

    if (-not $ts.ExitNodeOn) {
        Write-Log '当前没有启用 exit node，国内流量本来就是直连，无需写路由。' 'WARN'
    }

    $ks = Get-KillswitchProcess
    $bypass = Test-EgressBypass -Uplink $v4
    if ($ks.Count -gt 0 -or $bypass.State -eq 'blocked') {
        if ($DryRun -and -not $Force) {
            Write-Log ('预演：检测到 killswitch 拦截（{0}），正式执行前需先 unlock 或打补丁。' -f $bypass.State) 'WARN'
        } elseif (-not $Force) {
            if ($Quiet) {
                # watch 每轮都会走到这里，只留一行，别把日志刷爆
                throw ("killswitch 仍拦截非隧道出站（{0}）：需打补丁或先 unlock" -f $bypass.State)
            }
            Write-Log '检测到 Tailscale 的 exit-node killswitch 正在拦截非隧道出站。' 'ERROR'
            Write-Log ("  真实出站自检：{0}（{1}）" -f $bypass.State, $bypass.Detail) 'ERROR'
            Write-Log '  处理方式二选一：' 'ERROR'
            Write-Log '    a) 给 Tailscale 打补丁 patches\tailscale-allow-non-default-routes.patch 并重新编译（推荐，永久生效）' 'ERROR'
            Write-Log '    b) 先跑 tailnetsplit.ps1 unlock（临时，重启/重连后失效）' 'ERROR'
            Write-Log '  确实要硬写路由可用 -Force（此时国内流量仍会被拦，等于白写）。' 'ERROR'
            throw 'killswitch 未解除，已中止。'
        } else {
            Write-Log '检测到 killswitch，但指定了 -Force，继续写路由。' 'WARN'
        }
    }

    $plan = @{ IPv4 = @(); IPv6 = @() }
    $table4 = Get-RouteTable IPv4
    $def4 = $table4['0.0.0.0/0']
    if (-not $def4 -or [int]$def4.ifIndex -ne [int]$v4.IfIndex) {
        Write-Log ("注意：{0} 不是当前 IPv4 默认路由的持有者。确认它是正确的上行，否则用 -UplinkAlias 指定。" -f $v4.Alias) 'WARN'
    }
    foreach ($p in (Get-CnPrefixes IPv4)) {
        $cur = $table4[$p]
        if ($cur -and [int]$cur.ifIndex -eq $v4.IfIndex -and (Format-NextHop $cur.NextHop) -eq (Format-NextHop $v4.NextHop)) { continue }
        $plan.IPv4 += $p
    }
    $table6 = $null
    if ($v6) {
        $table6 = Get-RouteTable IPv6
        foreach ($p in (Get-CnPrefixes IPv6)) {
            $cur = $table6[$p]
            if ($cur -and [int]$cur.ifIndex -eq $v6.IfIndex -and (Format-NextHop $cur.NextHop) -eq (Format-NextHop $v6.NextHop)) { continue }
            $plan.IPv6 += $p
        }
    }

    Write-Log ("上行: {0} (if {1}) gw={2}；待写入 国内 IPv4 路由 {3} 条 / IPv6 路由 {4} 条" -f `
        $v4.Alias, $v4.IfIndex, $v4.NextHop, $plan.IPv4.Count, $plan.IPv6.Count)

    if ($DryRun) {
        $plan.IPv4 | Select-Object -First 5 | ForEach-Object { Write-Log "  [dry-run] ipv4 add route $_ -> $($v4.NextHop)" }
        $plan.IPv6 | Select-Object -First 5 | ForEach-Object { Write-Log "  [dry-run] ipv6 add route $_ -> $($v6.NextHop)" }
        return
    }
    if ($plan.IPv4.Count -eq 0 -and $plan.IPv6.Count -eq 0) {
        Write-Log '路由已是最新，无需变更。'
        return
    }

    $cmds = [System.Collections.Generic.List[string]]::new()
    if ($plan.IPv4.Count -gt 0) {
        $cmds.Add('interface ipv4')
        foreach ($p in $plan.IPv4) {
            $cmds.Add(('add route prefix={0} interface={1} nexthop={2} store=active' -f $p, $v4.IfIndex, $v4.NextHop))
        }
    }
    if ($v6 -and $plan.IPv6.Count -gt 0) {
        $cmds.Add('interface ipv6')
        foreach ($p in $plan.IPv6) {
            $cmds.Add(('add route prefix={0} interface={1} nexthop={2} store=active' -f $p, $v6.IfIndex, $v6.NextHop))
        }
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-NetshRoutes -Commands $cmds.ToArray()
    $sw.Stop()

    # 复检：实测 6k 条路由时单次 Find-NetRoute 要 540ms，抽 35 条已接近整表读取的耗时（9s），
    # 所以改成「读一次整表 + 全量核对」——耗时相当，但覆盖面从 35 条变成 4288 条。
    $ok4 = 0; $ok6 = 0
    if ($plan.IPv4.Count -gt 0) {
        $chk4 = Get-RouteTable IPv4
        $ok4 = @($plan.IPv4 | Where-Object {
            $r = $chk4[$_]
            $r -and ([int]$r.ifIndex -eq [int]$v4.IfIndex) -and ((Format-NextHop $r.NextHop) -eq (Format-NextHop $v4.NextHop))
        }).Count
    }
    if ($v6 -and $plan.IPv6.Count -gt 0) {
        $chk6 = Get-RouteTable IPv6
        $ok6 = @($plan.IPv6 | Where-Object {
            $r = $chk6[$_]
            $r -and ([int]$r.ifIndex -eq [int]$v6.IfIndex) -and ((Format-NextHop $r.NextHop) -eq (Format-NextHop $v6.NextHop))
        }).Count
    }
    $bad = ($plan.IPv4.Count - $ok4) + ($plan.IPv6.Count - $ok6)
    $level = if ($bad -eq 0) { 'INFO' } else { 'WARN' }
    Write-Log ("写入完成：IPv4 {0}/{1} 条已生效，IPv6 {2}/{3} 条已生效（全量核对，失败 {4} 条），netsh 耗时 {5:N1}s" -f `
        $ok4, $plan.IPv4.Count, $ok6, $plan.IPv6.Count, $bad, $sw.Elapsed.TotalSeconds) $level
    if ($bad -gt 0) { Write-Log '  有路由没写进去：多半是网关不可达或权限不足。可重跑 apply（幂等，只补差量）。' 'WARN' }

    [pscustomobject]@{
        appliedAt  = (Get-Date).ToString('o')
        uplink4    = $v4
        uplink6    = $v6
        planned4   = $plan.IPv4.Count
        planned6   = $plan.IPv6.Count
        sampleOk4  = $ok4
        sampleOk6  = $ok6
        killswitch = ($ks.Count -gt 0)
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:StateFile -Encoding utf8
}

function Get-SampleAddress {
    <# 取前缀内第一个可探测地址（网络地址 +1），供 Find-NetRoute 抽样 #>
    param([string]$Prefix)
    $p  = $Prefix -split '/'
    $ip = [System.Net.IPAddress]::Parse($p[0])
    $b  = $ip.GetAddressBytes()
    [Array]::Reverse($b)
    $n  = [System.Numerics.BigInteger]::new([byte[]]($b + [byte]0)) + 1
    $le = $n.ToByteArray()
    $full = New-Object byte[] $b.Length
    [Array]::Copy($le, $full, [Math]::Min($le.Length, $b.Length))
    [Array]::Reverse($full)
    ([System.Net.IPAddress]::new($full)).ToString()
}

function Invoke-Remove {
    $state = $null
    if (Test-Path -LiteralPath $script:StateFile) { $state = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json }

    $v4 = if ($state) { $state.uplink4 } else { Get-Uplink IPv4 }
    $v6 = if ($state) { $state.uplink6 } else { Get-Uplink IPv6 }

    # 候选上行：先信 state.json（当初写到哪块网卡），再补上「现在」的上行。
    # 换网卡/改网卡名/删了 state 之后，仍能把自己曾经写进去的路由摘干净。
    $cands4 = @()
    if ($v4) { $cands4 += $v4 }
    $now4 = Get-Uplink IPv4
    if ($now4 -and -not ($cands4 | Where-Object { [int]$_.IfIndex -eq [int]$now4.IfIndex -and (Format-NextHop $_.NextHop) -eq (Format-NextHop $now4.NextHop) })) {
        $cands4 += $now4
    }
    $cands6 = @()
    if ($v6) { $cands6 += $v6 }
    $now6 = Get-Uplink IPv6
    if ($now6 -and -not ($cands6 | Where-Object { [int]$_.IfIndex -eq [int]$now6.IfIndex -and (Format-NextHop $_.NextHop) -eq (Format-NextHop $now6.NextHop) })) {
        $cands6 += $now6
    }

    $cmds = [System.Collections.Generic.List[string]]::new()
    $n4 = 0; $n6 = 0
    if ($cands4.Count -gt 0) {
        $table = Get-RouteTable IPv4
        # 用平行数组做匹配，别在方法参数里拼 -f 字符串（逗号会被当成方法实参分隔符）
        $idx = @($cands4 | ForEach-Object { [int]$_.IfIndex })
        $hop = @($cands4 | ForEach-Object { Format-NextHop $_.NextHop })
        $hit = @(Get-CnPrefixes IPv4 | Where-Object {
            $r = $table[$_]
            $r -and ($idx -contains [int]$r.ifIndex) -and ($hop -contains (Format-NextHop $r.NextHop))
        })
        if ($hit.Count -gt 0) {
            $cmds.Add('interface ipv4')
            foreach ($p in $hit) {
                $r = $table[$p]
                $cmds.Add(('delete route prefix={0} interface={1} nexthop={2} store=active' -f $p, $r.ifIndex, (Format-NextHop $r.NextHop)))
            }
            $n4 = $hit.Count
        }
    }
    if ($cands6.Count -gt 0) {
        $table = Get-RouteTable IPv6
        $idx = @($cands6 | ForEach-Object { [int]$_.IfIndex })
        $hop = @($cands6 | ForEach-Object { Format-NextHop $_.NextHop })
        $hit = @(Get-CnPrefixes IPv6 | Where-Object {
            $r = $table[$_]
            $r -and ($idx -contains [int]$r.ifIndex) -and ($hop -contains (Format-NextHop $r.NextHop))
        })
        if ($hit.Count -gt 0) {
            $cmds.Add('interface ipv6')
            foreach ($p in $hit) {
                $r = $table[$p]
                $cmds.Add(('delete route prefix={0} interface={1} nexthop={2} store=active' -f $p, $r.ifIndex, (Format-NextHop $r.NextHop)))
            }
            $n6 = $hit.Count
        }
    }

    if ($DryRun) { Write-Log ("[dry-run] 将删除 IPv4 {0} 条 / IPv6 {1} 条" -f $n4, $n6); return }
    if ($n4 + $n6 -eq 0) { Write-Log '没有需要删除的路由。'; return }
    Invoke-NetshRoutes -Commands $cmds.ToArray()
    Write-Log ("已删除 IPv4 {0} 条 / IPv6 {1} 条" -f $n4, $n6)
    Remove-Item -LiteralPath $script:StateFile -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- 总开关 / 回滚

function Invoke-Off {
    <# 总开关 off：标记停用 + 摘掉国内路由。watch 之后只会空转，不会偷偷写回来。 #>
    Write-Log '总开关 -> off：标记停用并摘除国内直连路由'
    if (-not $DryRun) { Set-Pause $true 'manual off' }
    Invoke-Remove
    if ($RestoreTailscale) {
        if ($DryRun) { Write-Log '[dry-run] 将重启 Tailscale 服务以恢复 killswitch' }
        else {
            Restart-Service Tailscale -Force
            Write-Log 'Tailscale 服务已重启，killswitch 随 exit node 恢复'
        }
    } else {
        Write-Log '如果之前用 unlock 关过 killswitch，需要 off -RestoreTailscale（或 lock）才会恢复。'
    }
    Write-Log '已还原到「全部流量走 exit node」的原始状态。恢复分流：tailnetsplit.ps1 on'
}

function Invoke-On {
    Write-Log '总开关 -> on：清除停用标记并写入国内直连路由'
    if (-not $DryRun) { Set-Pause $false }
    Invoke-Apply
}

function Invoke-Panic {
    <# 紧急还原：先停 Tailscale 服务（瞬时回到全网直连），再清路由。
       路由清得慢也无所谓 —— 那时候它们指向的网关仍然是可用的本地网关。 #>
    Write-Log '紧急还原开始：停止 Tailscale 服务（此刻起全部流量走本地网络），再摘除国内路由' 'WARN'
    Write-Log '  注意：如果你是经 tailnet 远程连这台机器，停服务会切断这条连接 —— 那种场景请改用 off。' 'WARN'
    if (-not $DryRun) {
        Set-Pause $true 'panic'
        try { Stop-Service Tailscale -Force -ErrorAction Stop; Write-Log 'Tailscale 服务已停止' }
        catch { Write-Log ("停止 Tailscale 失败：{0}" -f $_.Exception.Message) 'ERROR' }
        Start-Sleep -Milliseconds 800
    }
    Invoke-Remove
    Write-Log '还原完成。恢复顺序：Start-Service Tailscale（或 off -RestoreTailscale），再 tailnetsplit.ps1 on'
}

# ---------------------------------------------------------------- 状态 / 验证

function Show-Status {
    $ts = Get-TailscaleState
    $v4 = Get-Uplink IPv4
    $v6 = Get-Uplink IPv6
    $ks = Get-KillswitchProcess
    $bypass = Test-EgressBypass -Uplink $v4

    Write-Host ''
    Write-Host '== 分流开关 ==' -ForegroundColor Cyan
    $task = Get-ScheduledTask -TaskName 'TailnetSplit' -ErrorAction SilentlyContinue
    $pauseInfo = $null
    if (Test-Paused) { $pauseInfo = Get-Content -LiteralPath $script:PauseFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json }
    Write-Host ("  总开关         : {0}" -f $(if (Test-Paused) { 'off（已暂停，watch 空转、apply 会拒绝）' } else { 'on' })) `
        -ForegroundColor $(if (Test-Paused) { 'Yellow' } else { 'Green' })
    if ($pauseInfo) {
        $pauseAt = if ($pauseInfo.at -is [datetime]) { $pauseInfo.at.ToString('yyyy-MM-dd HH:mm:ss') } else { $pauseInfo.at }
        Write-Host ("  停用时间/原因  : {0} / {1}" -f $pauseAt, $pauseInfo.reason)
    }
    Write-Host ("  开机守护任务   : {0}" -f $(if ($task) { '已注册（TailnetSplit）' } else { '未注册' }))
    Write-Host '  一键还原       : tailnetsplit.ps1 off（摘路由）| panic（停服务，瞬时）' -ForegroundColor DarkGray

    Write-Host '== Tailscale ==' -ForegroundColor Cyan
    Write-Host ("  backend        : {0}" -f $(if ($ts.Running) { 'Running' } else { '未运行/未登录' }))
    Write-Host ("  exit node      : {0}" -f $(if ($ts.ExitNodeOn) { "$($ts.ExitNodeName) ($($ts.ExitNodeId))" } else { '未启用' }))
    Write-Host ("  tailscale DNS  : {0}" -f $(if ($ts.DnsOn) { '接管中（国内域名可能解析到海外边缘）' } else { '未接管' }))

    Write-Host '== 上行链路 ==' -ForegroundColor Cyan
    if ($v4) { Write-Host ("  IPv4           : {0} (if {1}) gw={2} metric={3}" -f $v4.Alias, $v4.IfIndex, $v4.NextHop, $v4.Total) }
    else     { Write-Host '  IPv4           : 未找到' -ForegroundColor Yellow }
    if ($v6) { Write-Host ("  IPv6           : {0} (if {1}) gw={2}" -f $v6.Alias, $v6.IfIndex, $v6.NextHop) }
    else     { Write-Host '  IPv6           : 无（国内 IPv6 目的地会走 exit node）' -ForegroundColor Yellow }

    Write-Host '== killswitch ==' -ForegroundColor Cyan
    $envKnob = [Environment]::GetEnvironmentVariable('TS_ALLOW_NON_DEFAULT_ROUTES', 'Machine')
    Write-Host ("  TS_ALLOW_NON_DEFAULT_ROUTES: {0}" -f $(if ($envKnob) { "$envKnob（补丁已启用，需重启 Tailscale 服务生效）" } else { '未设置（未打补丁/未启用）' }))
    Write-Host ("  /firewall 子进程: {0}" -f $(if ($ks.Count) { ($ks.ProcessId -join ',') } else { '未发现（或未提权看不到命令行）' }))
    $c = switch ($bypass.State) {
        'ok'      { 'Green' }
        'blocked' { 'Red' }
        default   { 'Yellow' }
    }
    Write-Host ("  物理链路自检   : {0}  {1}" -f $bypass.State, $bypass.Detail) -ForegroundColor $c

    Write-Host '== 国内路由 ==' -ForegroundColor Cyan
    if ($v4) {
        $table = Get-RouteTable IPv4
        $cn = @(Get-CnPrefixes IPv4)
        $ok = @($cn | Where-Object { $table[$_] -and [int]$table[$_].ifIndex -eq $v4.IfIndex -and (Format-NextHop $table[$_].NextHop) -eq (Format-NextHop $v4.NextHop) }).Count
        Write-Host ("  IPv4           : {0}/{1} 条已指向 {2}" -f $ok, $cn.Count, $v4.Alias)
    }
    if ($v6) {
        $table6 = Get-RouteTable IPv6
        $cn6 = @(Get-CnPrefixes IPv6)
        $ok6 = @($cn6 | Where-Object { $table6[$_] -and [int]$table6[$_].ifIndex -eq $v6.IfIndex -and (Format-NextHop $table6[$_].NextHop) -eq (Format-NextHop $v6.NextHop) }).Count
        Write-Host ("  IPv6           : {0}/{1} 条已指向 {2}" -f $ok6, $cn6.Count, $v6.Alias)
    }
    if (Test-Path -LiteralPath $script:StateFile) {
        $s = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json
        Write-Host ("  上次写入       : {0}" -f $s.appliedAt)
    }
    $meta = Join-Path $DataDir 'meta.json'
    if (Test-Path -LiteralPath $meta) {
        $m = Get-Content -LiteralPath $meta -Raw | ConvertFrom-Json
        Write-Host ("  清单生成时间   : {0}" -f $m.generatedAt)
    }
    Write-Host ''
}

function Invoke-Verify {
    $v4 = Get-Uplink IPv4
    if (-not $v4) { throw '找不到上行网卡' }

    Write-Host ''
    Write-Host ("按目的地看当前命中的路由（上行应为 {0}，海外应为 Tailscale）：" -f $v4.Alias) -ForegroundColor Cyan
    $targets = [ordered]@{
        '223.5.5.5'      = '国内 · 阿里 DNS'
        '114.114.114.114'= '国内 · 114 DNS'
        '119.29.29.29'   = '国内 · DNSPod'
        '180.101.50.242' = '国内 · 百度'
        '1.1.1.1'        = '海外 · Cloudflare'
        '8.8.8.8'        = '海外 · Google DNS'
    }
    # 出口节点的 100.x 地址从 tailscale status 里取，不写死
    $tsNow = Get-TailscaleState
    if ($tsNow.ExitNodeIp) { $targets[$tsNow.ExitNodeIp] = 'tailnet · exit node' }
    $names = @{}
    foreach ($a in (Get-NetAdapter -ErrorAction SilentlyContinue)) { $names[[int]$a.ifIndex] = $a.Name }
    foreach ($ip in $targets.Keys) {
        $r = Find-NetRoute -RemoteIPAddress $ip -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($r) {
            $alias = $names[[int]$r.InterfaceIndex]
            $color = if ($alias -eq 'Tailscale') { 'Yellow' } else { 'Green' }
            Write-Host ("  {0,-16} {1,-22} -> {2} (if {3})" -f $ip, $targets[$ip], $alias, $r.InterfaceIndex) -ForegroundColor $color
        } else {
            Write-Host ("  {0,-16} {1,-22} -> 无路由" -f $ip, $targets[$ip]) -ForegroundColor Red
        }
    }

    $bypass = Test-EgressBypass -Uplink $v4
    Write-Host ''
    Write-Host ("物理链路自检（源地址 {0}，目标 223.5.5.5/1.1.1.1:443）：{1} {2}" -f $bypass.Source, $bypass.State, $bypass.Detail) `
        -ForegroundColor $(if ($bypass.State -eq 'ok') { 'Green' } else { 'Red' })
    if ($bypass.State -eq 'blocked') {
        Write-Host '  说明：killswitch 仍在按出站网卡拦截（与目的地无关），包被 WFP 丢掉。见 -Action unlock 或打补丁。' -ForegroundColor Yellow
    } elseif ($bypass.State -eq 'timeout') {
        Write-Host '  说明：两个探针都超时 —— 通常是本机没网或网关不通，与 killswitch 无关。' -ForegroundColor Yellow
    }
    Write-Host ''
}

# ---------------------------------------------------------------- 计划任务 / 守护

function Invoke-TaskInstall {
    # 用当前宿主解释器，而不是硬编码 pwsh.exe —— 别人机器上可能只有 Windows PowerShell 5.1
    $hostExe = (Get-Process -Id $PID).Path
    $action = New-ScheduledTaskAction -Execute $hostExe -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action watch -IntervalSeconds {1}' -f $PSCommandPath, $IntervalSeconds)
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName 'TailnetSplit' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-Log ("已注册计划任务 TailnetSplit（{0} 以 SYSTEM 身份常驻 watch）" -f $hostExe)
    Write-Log ('手动看日志：Get-Content "{0}" -Tail 30' -f $script:LogFile)
}

function Invoke-TaskRemove {
    Unregister-ScheduledTask -TaskName 'TailnetSplit' -Confirm:$false -ErrorAction SilentlyContinue
    Write-Log '已删除计划任务 TailnetSplit'
}

function Invoke-Unlock {
    $ks = Get-KillswitchProcess
    if (-not $ks -or $ks.Count -eq 0) {
        Write-Log '没发现 /firewall 子进程（可能已打补丁，或当前没有启用 exit node）。' 'WARN'
    } else {
        foreach ($p in $ks) {
            Write-Log ("结束 killswitch 子进程 PID {0}" -f $p.ProcessId)
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Seconds 2
    }
    $v4 = Get-Uplink IPv4
    $t = Test-EgressBypass -Uplink $v4
    if ($t.State -eq 'ok') {
        Write-Log "解锁成功：物理链路直连可用（{0}）" -f $t.Detail
    } else {
        Write-Log ("解锁后自检仍为 {0}（{1}）。说明拦截来自别处，建议改用补丁方案。" -f $t.State, $t.Detail) 'ERROR'
    }
}

function Invoke-Lock {
    Restart-Service Tailscale -Force
    Start-Sleep -Seconds 3
    Write-Log '已重启 Tailscale 服务（killswitch 会随 exit node 恢复）'
}

function Invoke-Watch {
    Write-Log ("watch 启动：间隔 {0}s，日志 {1}" -f $IntervalSeconds, $script:LogFile)
    $last = ''
    $pausedLogged = $false
    $noUplinkLogged = $false
    $lastKillAttempt = [datetime]::MinValue
    $fails = 0
    $sleep = $IntervalSeconds
    while ($true) {
        try {
            if (Test-Paused) {
                if (-not $pausedLogged) { Write-Log '总开关 off：watch 空转，不写任何路由' 'WARN'; $pausedLogged = $true }
                Start-Sleep -Seconds $IntervalSeconds
                continue
            }
            if ($pausedLogged) { Write-Log '总开关恢复 on：watch 继续工作'; $pausedLogged = $false; $last = '' }

            $ts = Get-TailscaleState
            $v4 = Get-Uplink IPv4
            $v6 = Get-Uplink IPv6
            if (-not $v4) {
                # 开机早期 / 断网 / 只有 IPv6 的机器：还没有 IPv4 上行，别把它当异常刷日志
                if (-not $noUplinkLogged) { Write-Log '当前没有可用的物理上行（开机或断网中），等待…' 'WARN'; $noUplinkLogged = $true; $last = '' }
                Start-Sleep -Seconds $IntervalSeconds
                continue
            }
            if ($noUplinkLogged) { Write-Log '物理上行恢复，继续守护'; $noUplinkLogged = $false; $last = '' }
            $sig = New-StateSignature -V4 $v4 -V6 $v6 -Ts $ts
            if ($sig -ne $last) {
                Write-Log ("拓扑变化，重算（exit node={0}, 上行={1}/{2}）" -f $ts.ExitNodeName, $v4.Alias, $v4.NextHop)
                Invoke-Apply -Quiet
                $last = New-StateSignature -V4 (Get-Uplink IPv4) -V6 (Get-Uplink IPv6) -Ts (Get-TailscaleState)
            }
            if ($AutoUnlock) {
                $bypass = Test-EgressBypass -Uplink $v4 -TimeoutMs 2000
                if ($bypass.State -eq 'blocked' -and ((Get-Date) - $lastKillAttempt).TotalMinutes -ge 1) {
                    $lastKillAttempt = Get-Date
                    Write-Log '物理链路被 killswitch 拦截，尝试解锁…' 'WARN'
                    Invoke-Unlock
                }
            }
            # 成功一轮：清退避
            if ($fails -gt 0) { Write-Log ("watch 恢复正常（此前连续失败 {0} 次）" -f $fails); $fails = 0 }
            $sleep = $IntervalSeconds
        } catch {
            $fails++
            # 指数退避：失败一次 2 倍，最多 5 分钟。实测每次重算要读整表（6k 条时约 9s），
            # 不设上限就会每 10 秒烧掉 1s CPU 并把日志刷爆。
            $sleep = [int][Math]::Min($IntervalSeconds * [Math]::Pow(2, [Math]::Min($fails, 5)), 300)
            Write-Log ("watch 循环异常（连续第 {0} 次，{1}s 后重试）：{2}" -f $fails, $sleep, $_.Exception.Message) 'ERROR'
        }
        Start-Sleep -Seconds $sleep
    }
}

# ---------------------------------------------------------------- DNS 分流

function Get-TailnetSuffix {
    try {
        $j = & tailscale status --json 2>$null | ConvertFrom-Json
        $dns = $j.Self.DNSName                                  # self.example-tailnet.ts.net.
        if ($dns -and $dns.Contains('.')) {
            return '.' + (($dns.TrimEnd('.') -split '\.', 2)[1])  # .example-tailnet.ts.net
        }
    } catch { }
    return $null
}

function Invoke-DnsDomestic {
    <# exit node 的 DNS 会把国内域名解析到海外边缘（实测 taobao -> 155.102.x），
       导致「路由分流了但站点仍被绕到海外」。这里把 DNS 交回国内，MagicDNS 用 NRPT 兜住。 #>
    $v4 = Get-Uplink IPv4
    if (-not $v4) { throw '找不到上行网卡' }
    $suffix = Get-TailnetSuffix
    Write-Log ("上行 {0}；tailnet 后缀 {1}；国内 DNS {2}" -f $v4.Alias, $suffix, ($DnsServers -join ', '))

    if ($DryRun) {
        Write-Log '[dry-run] tailscale set --accept-dns=false'
        Write-Log ("[dry-run] {0} 的 DNS -> {1}" -f $v4.Alias, ($DnsServers -join ', '))
        Write-Log ("[dry-run] NRPT 规则：{0} -> 100.100.100.100（保住 MagicDNS）" -f $suffix)
        return
    }

    & tailscale set --accept-dns=false | Out-Null
    Set-DnsClientServerAddress -InterfaceIndex $v4.IfIndex -ServerAddresses $DnsServers

    $ruleName = 'TailnetSplit-MagicDNS'
    Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object DisplayName -eq $ruleName |
        Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue
    if ($suffix) {
        Add-DnsClientNrptRule -Namespace $suffix -NameServers '100.100.100.100' -DisplayName $ruleName -ErrorAction SilentlyContinue | Out-Null
    }
    Clear-DnsClientCache

    if ($suffix) {
        $magic = $suffix.TrimStart('.')
        $selfHost = $env:COMPUTERNAME.ToLowerInvariant()
        $r = Resolve-DnsName ("{0}.{1}" -f $selfHost, $magic) -Type A -QuickTimeout -ErrorAction SilentlyContinue
        if (-not $r) {
            Write-Log '关闭 accept-dns 后 100.100.100.100 已不再应答 MagicDNS，已撤回 NRPT 规则（请用 100.x IP 访问 tailnet 设备）。' 'WARN'
            Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object DisplayName -eq $ruleName |
                Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue
        } else {
            Write-Log 'MagicDNS 仍可通过 NRPT 规则解析。'
        }
    }

    $test = Resolve-DnsName 'www.taobao.com' -Type A -QuickTimeout -ErrorAction SilentlyContinue |
        Where-Object IPAddress | Select-Object -ExpandProperty IPAddress
    Write-Log ("国内域名解析抽样 www.taobao.com -> {0}" -f ($test -join ','))
    Write-Log 'DNS 已切回国内。回滚：tailnetsplit.ps1 dns-restore'
}

function Invoke-DnsRestore {
    $ruleName = 'TailnetSplit-MagicDNS'
    Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object DisplayName -eq $ruleName |
        Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue
    $v4 = Get-Uplink IPv4
    if ($v4) { Set-DnsClientServerAddress -InterfaceIndex $v4.IfIndex -ResetServerAddresses }
    if (-not $DryRun) { & tailscale set --accept-dns=true | Out-Null }
    Clear-DnsClientCache
    Write-Log 'DNS 已恢复：Tailscale 重新接管解析，网卡 DNS 回到 DHCP。'
}

# ---------------------------------------------------------------- 入口

switch ($Action) {
    'status'   { Show-Status }
    'verify'   { Invoke-Verify }
    'apply'    { Assert-Admin '写路由'; Invoke-Apply }
    'remove'   { Assert-Admin '删路由'; Invoke-Remove }
    'on'       { Assert-Admin '启用分流'; Invoke-On }
    'off'      { Assert-Admin '停用分流'; Invoke-Off }
    'panic'    { Assert-Admin '紧急还原'; Invoke-Panic }
    'watch'    { Assert-Admin '常驻守护'; Invoke-Watch }
    'unlock'   { Assert-Admin '结束 killswitch 子进程'; Invoke-Unlock }
    'lock'     { Assert-Admin '重启 Tailscale 服务'; Invoke-Lock }
    'dns-domestic' { Assert-Admin '改 DNS 配置'; Invoke-DnsDomestic }
    'dns-restore'  { Assert-Admin '恢复 DNS 配置'; Invoke-DnsRestore }
    'task-install' { Assert-Admin '注册计划任务'; Invoke-TaskInstall }
    'task-remove'  { Assert-Admin '删除计划任务'; Invoke-TaskRemove }
}
