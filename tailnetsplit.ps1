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
    apply / setup 会自动解除这一层（等同于 unlock），用户不必记住先后顺序；
    想要永久生效、且不再动 Tailscale 进程，就打 patches\ 里的补丁。

.PARAMETER Action
    setup         一条命令走完：写路由 → DNS 分流（killswitch 自动处理，需管理员）。
                  新手只需要这一条 + task-install
    status        查看当前状态（无需管理员）
    apply         写入国内直连路由（需管理员）。检测到 killswitch 会先自动解锁再写
    remove        移除本工具写入的路由（需管理员）
    watch         常驻守护：网络/出口变化时自动重算（需管理员）
    verify        验证分流：先看内核会把每个目的地送到哪块网卡，再真发请求看两个方向
                  的公网出口 IP 分别是什么，最后给出「配置对但走不通」之类的判定（无需管理员）
    log           看日志尾部，按 WARN/ERROR 上色（-Lines 控制行数，无需管理员）
    unlock        临时关掉 killswitch（结束 tailscaled 的 /firewall 子进程，需管理员）
    lock          重启 Tailscale 服务恢复 killswitch（需管理员）
    dns-domestic  按 data\cn-domains.txt 给国内域名后缀加 NRPT（走国内解析器），其余仍交给 Tailscale（需管理员）
    dns-restore   删掉这些 NRPT 规则，回到全部走 Tailscale（需管理员）
    task-install  注册开机自启的守护计划任务（需管理员）
    task-remove   删除该计划任务（需管理员）

.PARAMETER NoProbe
    verify 时跳过「真发请求测公网 IP」那一步，只看路由命中（不想等网络 / 只想快速看一眼时用）。

.PARAMETER Lines
    log 动作显示的行数，默认 40。

.EXAMPLE
    pwsh -File .\tailnetsplit.ps1 setup
    pwsh -File .\tailnetsplit.ps1 task-install
    pwsh -File .\tailnetsplit.ps1 verify
    pwsh -File .\tailnetsplit.ps1 status
    pwsh -File .\tailnetsplit.ps1 log -Lines 120
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'apply', 'remove', 'watch', 'verify', 'log', 'on', 'off', 'panic',
                 'unlock', 'lock', 'dns-domestic', 'dns-restore', 'task-install', 'task-remove', 'setup', 'help')]
    [string]$Action = 'status',

    # 只打印计划，不修改系统
    [switch]$DryRun,

    # verify 时跳过「真发请求看公网 IP」这一步（只想看路由命中、不想等网络时用）
    [switch]$NoProbe,

    # verify「覆盖对账」抽样条数。族间按清单条数分配名额，族内按掩码长度排序后等距取，
    # 免得 /32 与 /8 混排时只抽到某一段。
    [int]$SampleN = 200,

    # verify「覆盖对账」全量核对（当前 6115 条，实测仍在 1 秒内；排查路由冲突时用）
    [switch]$Full,

    # verify 发现覆盖冲突时返回非 0。默认只报告：verify 是日常肉眼体检，
    # 一上来就非 0 会把既有脚本和习惯弄坏，要接 CI 的人自己带这个开关。
    [switch]$Strict,

    # log 动作显示的行数
    [int]$Lines = 40,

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

    # 退回 netsh -f 写路由（默认走 IP Helper API，快 15~25 倍）。
    # 只在 API 加载失败、或排查疑难问题时用。
    [switch]$LegacyNetsh,

    # 是否把「微信 / 公众号」这类腾讯系补充网段（data\wechat-extra-*.txt）并入国内清单。
    # 默认关闭：本工具的主体是国家级 CN 段分流，微信补充清单是特定 App 的解析快照，
    # 会过期、也带个人取舍，不该在用户不知情时默认塞进主清单、还默认在 verify 里跑微信断言。
    # 显式 -IncludeWechat 开启，-IncludeWechat:$false 关闭；两者的取舍都会记进 state.json，
    # 之后 setup / apply / watch / task-install 没带开关时沿用上次的选择。
    [switch]$IncludeWechat,

    # 是否把「Phone Link / 手机连接」相关的微软云端补充网段（data\phonelink-extra-*.txt）并入国内清单。
    # 默认关闭，与 -IncludeWechat 同构：这些段是微软 / Azure 的公共网段，同一段里可能还跑着别的
    # 微软服务，整段拉直属个人取舍，不该在用户不知情时默认并入，也不该混进主 cn-v4 / cn-v6 清单。
    # 显式 -IncludePhoneLink 开启，-IncludePhoneLink:$false 关闭；取舍记进 state.json 的 includePhoneLink。
    [switch]$IncludePhoneLink,

    # 内部用：标记已提权
    [switch]$Elevated
)

# Assert-Admin 提权时只能用 `-File` 传参，而 -File 模式不会把 "a,b" 拆成数组，
# 会当成一个字符串绑进来（于是 $DnsServers 变成 @('a,b')，后面 Set-DnsClientServerAddress 必失败）。
# 在入口统一拆一次，也顺手兼容用户手写 -DnsServers "1.1.1.1,2.2.2.2"。
if ($DnsServers.Count -eq 1 -and $DnsServers[0] -match ',') {
    $DnsServers = @($DnsServers[0] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

$ErrorActionPreference = 'Stop'
$script:Root      = $PSScriptRoot
$script:DataDir   = Join-Path $Root 'data'
$script:StateDir  = Join-Path $Root 'state'
$script:StateFile = Join-Path $StateDir 'state.json'
$script:PauseFile = Join-Path $StateDir 'PAUSED'
$script:LogFile   = Join-Path $StateDir 'tailnetsplit.log'
# watch 的存活凭证。故意独立于 state.json：那份是 apply 的账本，写者一多就得抢锁，
# 而心跳只是「我还在转」的旁证，几十字节、每轮覆盖写一次。
$script:HeartbeatFile = Join-Path $StateDir 'heartbeat.json'
# 单写者锁。存在感极低（0 字节、进程退出由内核自动释放），但它是「路由表 + state.json
# 只能有一个写者」的唯一屏障。绝不删除这个文件：删了再建会引入删-重建竞态。
$script:LockFile  = Join-Path $StateDir '.lock'
$script:Version = '1.2.5'
# dns-domestic 之前网卡上的真实 DNS。有它，dns-restore 才能还原成原值，
# 而不是把用户手动设的静态 DNS 一并清成 DHCP。
$script:DnsBackupFile = Join-Path $StateDir 'dns-backup.json'
$script:V4File    = Join-Path $DataDir 'cn-v4.txt'
# 微信系补充路由：国内解析微信系域名实际返回、但未被 cn-v4 / cn-v6 覆盖的 /24 与 /64
# （tools\update-wechat-extra.ps1 生成，可重跑刷新。这是快照 —— 微信会换 IP，清单会过期）
$script:WechatExtraFile = Join-Path $DataDir 'wechat-extra-v4.txt'
$script:WechatExtraV6File = Join-Path $DataDir 'wechat-extra-v6.txt'
$script:WechatDomainFile = Join-Path $DataDir 'wechat-domains.txt'
# Phone Link（手机连接）补充路由：CrossDeviceService / PhoneExperienceHost / YourPhoneAppProxyHost
# 实际连到、且未被 cn-v4 / cn-v6 覆盖的微软云端 /24（IPv6 取 /32）。
# tools\update-phonelink-extra.ps1 采样生成。20.189.170.0/24、13.107.6.0/24 属微软 / Azure 公共段，
# 同段里可能跑着别的微软服务，所以与微信系一样只做默认关闭的显式开关，永不进主清单。
$script:PhoneLinkExtraFile = Join-Path $DataDir 'phonelink-extra-v4.txt'
$script:PhoneLinkExtraV6File = Join-Path $DataDir 'phonelink-extra-v6.txt'
$script:V6File    = Join-Path $DataDir 'cn-v6.txt'
# DNS 分域：这些域名后缀走国内解析器，其余交给 Tailscale 的 catch-all（经 exit node）。
$script:CnDomainFile = Join-Path $DataDir 'cn-domains.txt'
$script:CnRulePrefix = 'TailnetSplit-CN-'

# 微信系补充网段（可选能力）的取舍：只有显式 -IncludeWechat / -IncludeWechat:$false 才算「这次要改」，
# 不传则沿用 state.json 里上次的记录；两者都没有时按「关闭」处理（见 Test-IncludeWechat）。
$script:IncludeWechatExplicit = $PSBoundParameters.ContainsKey('IncludeWechat')
$script:IncludeWechatValue = [bool]$IncludeWechat

# Phone Link 补充网段同理：显式参数 > state.json 的 includePhoneLink > 默认关闭。
$script:IncludePhoneLinkExplicit = $PSBoundParameters.ContainsKey('IncludePhoneLink')
$script:IncludePhoneLinkValue = [bool]$IncludePhoneLink

New-Item -ItemType Directory -Path $StateDir -Force | Out-Null

# ---------------------------------------------------------------- 基础工具

function Write-Log {
    # [CmdletBinding()] 不是为了 -Verbose，是为了「参数名拼错就报错」：
    # 普通函数（非 advanced function）会把未识别的参数静默塞进 $args，
    # 于是 `Write-Log "…{0}" -f $x` 这种写错括号的调用不报错、{0} 原样打印、参数丢失。
    [CmdletBinding()]
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding utf8 -ErrorAction SilentlyContinue
}

function Format-Cell {
    <# 按「显示宽度」补空格。PowerShell 的 -f 定宽按字符数算，一个汉字算 1，
       但终端里占 2 列，所以含中文的表格会歪。这里把 U+2E80 以上（CJK/全角）按 2 算。 #>
    param([string]$Text, [int]$Width)
    if ($null -eq $Text) { $Text = '' }
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $w += if ([int]$ch -gt 0x2E80) { 2 } else { 1 }
    }
    if ($w -lt $Width) { return $Text + (' ' * ($Width - $w)) }
    return $Text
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
        # 原子写：status / watch 都在读这个文件，半截 JSON 会让「总开关」显示成读不出来
        Write-JsonAtomic -Path $script:PauseFile -Depth 2 `
            -Object ([pscustomobject]@{ at = (Get-Date).ToString('o'); reason = $Reason })
    } else {
        Remove-Item -LiteralPath $script:PauseFile -Force -ErrorAction SilentlyContinue
    }
}

function Set-Heartbeat {
    <# watch 每轮覆盖写一次（默认 30 秒），status 据此回答「活着吗、多久没动过」。
       写失败只记一行日志，绝不 throw —— 心跳是旁证，不能因为它停掉分流主循环。 #>
    param(
        [int]$Rounds = 0,
        [string]$Sig = '',
        [switch]$Stopped
    )
    try {
        $o = [ordered]@{
            at              = (Get-Date).ToString('o')
            pid             = $PID
            intervalSeconds = $IntervalSeconds
            rounds          = $Rounds
            # 只留指纹末段：够比对「有没有换拓扑」，又不把 state 指纹写得到处都是
            lastSigShort    = if ($Sig) { $Sig.Substring([Math]::Max(0, $Sig.Length - 24)) } else { '' }
            version         = $script:Version
        }
        if ($Stopped) { $o['stoppedAt'] = (Get-Date).ToString('o') }
        $o | ConvertTo-Json | Set-Content -LiteralPath $script:HeartbeatFile -Encoding utf8 -ErrorAction Stop
        $script:HeartbeatWarned = $false
    } catch {
        if (-not $script:HeartbeatWarned) {
            $script:HeartbeatWarned = $true
            Write-Log ("心跳写入失败（不影响分流，下一轮重试）：{0}" -f $_.Exception.Message) 'WARN'
        }
    }
}

function Write-JsonAtomic {
    <# 原子落盘 JSON：先写同目录临时文件，再一步换掉目标。
       目的不是性能，是「并发可见性」：status / verify 随时在读 state.json，
       而 Set-Content 是截断再写 —— 读到半截 JSON 就 ConvertFrom-Json 抛错，表现成工具偶发坏掉。
       临时文件必须与目标同目录（同卷），否则 File.Replace 会失败。 #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowNull()]$Object,
        [int]$Depth = 6
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = '{0}.{1}.tmp' -f $Path, $PID
    $json = $Object | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    # 有 3 参 Move（.NET Core 3+ / pwsh 7）就优先用它：同卷是 MoveFileEx(REPLACE_EXISTING)，一步换掉且不需要备份文件。
    if (-not (Test-Path variable:script:HasMoveOverwrite)) {
        $script:HasMoveOverwrite = [bool]([IO.File].GetMethods() |
            Where-Object { $_.Name -eq 'Move' -and $_.GetParameters().Count -eq 3 })
    }
    try {
        if ($script:HasMoveOverwrite) {
            [IO.File]::Move($tmp, $Path, $true)
        } elseif (Test-Path -LiteralPath $Path) {
            # .NET Framework 没有覆盖式 Move，只能 Replace。第三参必须传真正的 null：
            # PowerShell 的 $null 会被绑成空字符串，于是报 "The path is empty"（v1.2.0 首测就踩到了）
            [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $Path)
        }
    } catch {
        # 网络盘 / 跨卷 / 目标被独占：降级成「删旧 + 改名」。这一瞬间不是原子的，所以要留 WARN
        Write-Log ("原子写失败（{0}），降级为非原子写入：{1}" -f $_.Exception.Message, $Path) 'WARN'
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        [IO.File]::Move($tmp, $Path)
    }
}

function Enter-StateLock {
    <# 单写者：独占打开 state\.lock（FileShare.None），拿到句柄才算拿到写权。
       为什么不做「读锁里的 PID、判断是否陈旧、接管」：独占句柄下别的进程连读都读不到，
       那套逻辑只会自己和自己打架；而进程退出/崩溃时 Windows 内核会自动释放句柄，
       陈旧锁这个问题在文件句柄模型里根本不存在。
       拿不到时返回 $null，由调用方决定「跳过本轮」还是「等 2 秒后报错」。 #>
    param([int]$WaitSeconds = 0)
    if ($DryRun) { return $null }
    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $WaitSeconds))
    while ($true) {
        try {
            return [IO.File]::Open($script:LockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch {
            if ((Get-Date) -ge $deadline) { return $null }
            Start-Sleep -Milliseconds 150
        }
    }
}

function Exit-StateLock {
    param($Handle)
    if ($Handle) { try { $Handle.Dispose() } catch { } }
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
    # -File 只能传标量，所以这里用逗号拼成一个；脚本入口会再拆回数组（见文件顶部）
    if ($DnsServers)      { $argList += @('-DnsServers', ($DnsServers -join ',')) }
    if ($LegacyNetsh)     { $argList += '-LegacyNetsh' }
    # 显式开关必须透传。否则非管理员终端敲 `apply -IncludeWechat`（或 :$false）时，
    # 提权后的子进程收不到这个参数，只能退回 state.json 里的旧值 —— 用户的选择静默失效。
    if ($script:IncludeWechatExplicit) {
        $argList += if ($script:IncludeWechatValue) { '-IncludeWechat' } else { '-IncludeWechat:$false' }
    }
    # Phone Link 补充网段的开关同一条理由：不传就退回 state.json 里的旧值。
    if ($script:IncludePhoneLinkExplicit) {
        $argList += if ($script:IncludePhoneLinkValue) { '-IncludePhoneLink' } else { '-IncludePhoneLink:$false' }
    }
    $argList += @('-IntervalSeconds', $IntervalSeconds)

    # 关键：不能「拉起提权进程就 exit」。那样用户只看到一行「正在请求提权」，
    # 之后既不知道 UAC 有没有点，也不知道到底成没成 —— 这正是 task-install
    # 被反复怀疑「到底装没装」的原因。这里等它跑完，把日志尾部回显出来。
    $exe = (Get-Process -Id $PID).Path
    try {
        $pr = Start-Process -FilePath $exe -Verb RunAs -PassThru -ArgumentList $argList -ErrorAction Stop
    } catch {
        Write-Log ("提权被取消或启动失败：{0}" -f $_.Exception.Message) 'ERROR'
        Write-Host '  提权被取消，什么都没做。' -ForegroundColor Red
        exit 1
    }
    if (-not $pr) {
        Write-Log '提权被取消，操作未执行。' 'ERROR'
        exit 1
    }

    # watch 是常驻进程，提权窗口会一直开着，不能在这儿傻等
    if ($Action -eq 'watch') {
        Write-Host '  已在新窗口以管理员身份启动 watch（关掉那个窗口即停止；开机自启请用 task-install）。' -ForegroundColor Green
        exit 0
    }

    Write-Host '  已弹出 UAC：请在弹窗里点「是」。完成后这里会自动回显结果…' -ForegroundColor Yellow
    [void]$pr.WaitForExit()
    $code = $pr.ExitCode

    $tail = @()
    if (Test-Path -LiteralPath $script:LogFile) {
        $tail = @(Get-Content -LiteralPath $script:LogFile -Tail 15 -Encoding utf8 -ErrorAction SilentlyContinue)
    }
    if ($tail.Count -gt 0) {
        Write-Host '  --- 提权进程输出 ---' -ForegroundColor DarkGray
        foreach ($l in $tail) { Write-Host ("  {0}" -f $l) -ForegroundColor DarkGray }
    }
    if ($code -eq 0) { Write-Host '  ✓ 已完成（退出码 0）' -ForegroundColor Green }
    else             { Write-Host ("  ✗ 失败（退出码 {0}），见上面日志" -f $code) -ForegroundColor Red }
    exit $code
}

# ---------------------------------------------------------------- 拓扑探测

# 虚拟/VPN/TUN 网卡的关键字（出现在网卡名或描述里就排除）。别人的机器上常见：
# Hyper-V/WSL 的 vEthernet、WireGuard 的 Wintun、OpenVPN 的 TAP、Clash/mihomo 的 TUN、
# ZeroTier/Nebula/Hamachi、各家商业 VPN 的 WAN Miniport。
$script:VirtualKeywords = 'Tunnel|Tailscale|vEthernet|Hyper-V|Wintun|TAP-|TAP-Windows|WireGuard|OpenVPN|AnyConnect|Fortinet|GlobalProtect|ZeroTier|Nebula|Hamachi|Clash|Mihomo|Singbox|sing-box|Loopback|Bluetooth|WAN Miniport|Virtual|VMware|VirtualBox|Npcap'

# 取物理网卡 ifIndex 集合。
# 注意：`Get-NetAdapter -Physical` 首次调用要 4.9 秒（要额外走一次 CIM 查询），
# 而 `Get-NetAdapter` 只要 0.2 秒，返回对象上的 Virtual 属性足以区分物理/虚拟（Win8+ 都有）。
# 属性不存在的老系统才退回 -Physical。结果缓存 5 分钟。
$script:PhysIfCache = @{ Set = $null; At = [datetime]::MinValue }

function Get-PhysicalIfIndexSet {
    param([switch]$Refresh)
    if (-not $Refresh -and $null -ne $script:PhysIfCache.Set -and
        ((Get-Date) - $script:PhysIfCache.At).TotalMinutes -lt 5) {
        return $script:PhysIfCache.Set
    }
    # 直接查 CIM 的 MSFT_NetAdapter：实测 157 ms。
    # 对比本机实测：Get-NetAdapter 5.2 s、Get-NetAdapter -Physical 首次 4.9 s、Get-NetIPInterface 4.2 s
    # —— 全是同一条 CIM 慢路径，而 apply 每次运行都要付一次，所以绕开 cmdlet 直接查类。
    try {
        $rows = @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName MSFT_NetAdapter `
                    -Filter "Virtual=FALSE" -ErrorAction Stop)
        # InterfaceOperStatus: 1 = Up
        $set = @($rows | Where-Object { $_.InterfaceOperStatus -eq 1 } |
                 ForEach-Object { [int]$_.InterfaceIndex })
        $script:PhysIfCache = @{ Set = $set; At = (Get-Date) }
        return $set
    } catch { }

    # 老系统/裁剪系统没有 MSFT_NetAdapter（或没有 Virtual 属性）：退回官方 cmdlet（慢但准）
    try {
        $set = @(Get-NetAdapter -Physical -ErrorAction Stop |
                 Where-Object { $_.Status -eq 'Up' } |
                 ForEach-Object { [int]$_.ifIndex })
        $script:PhysIfCache = @{ Set = $set; At = (Get-Date) }
        return $set
    } catch {
        # 没有 NetAdapter 模块时返回 $null，退化为纯关键字过滤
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
    # 顺手把本接口该族的主地址带出来：Test-EgressBypass 要用它绑源地址直连，
    # 再单独查一次 Get-NetIPAddress 会多花 2~4 秒（又一条 CIM 慢路径）。
    $src = ''
    try {
        $u = $props.UnicastAddresses | Where-Object {
            $_.Address.AddressFamily -eq $af -and $_.Address.ToString() -notlike '169.254.*'
        } | Select-Object -First 1
        if ($u) { $src = ($u.Address.ToString() -split '%')[0] }
    } catch { }
    [pscustomobject]@{
        IfIndex     = [int]$idx
        Alias       = $Nic.Name
        NextHop     = $gwText
        SourceAddress = $src
        RouteMetric = 0
        IfMetric    = 0
        Total       = 0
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
        $c = if ($hit) { New-UplinkCandidate $hit $Family } else { $null }
        if ($c) { return $c }
        # 锁定的网卡不在了（笔记本从酒店 Wi-Fi 换到公司有线、或手动关了 Wi-Fi），
        # 或者它这一族没有网关 —— 都回退自动探测。锁定只是防「SYSTEM 环境把没插线的那块
        # 当成上行」，不是硬约束：旧实现在这里直接 throw，watch 每轮都炸、退避到 300 秒，
        # 连 IPv4 分流一起停摆，路由还指着已失效的网关。
        # 回退原因挂在 FallbackFrom 上（不在这里写日志，原因见文件其它 Get-Uplink 注释），
        # 由调用方按「状态变化」提示一次。
        $auto = Get-UplinkAuto $Family
        if ($auto) {
            $auto | Add-Member -NotePropertyName FallbackFrom -NotePropertyValue $ForceAlias -Force
            return $auto
        }
        if ($Family -eq 'IPv6') { return $null }
        throw "锁定的上行 '$ForceAlias' 不可用，自动探测也没找到其他 $Family 上行（Get-NetAdapter 看网卡名与状态）"
    }

    return Get-UplinkAuto $Family
}

function Get-UplinkAuto {
    <# 纯自动探测（不含 -UplinkAlias）。单独成函数，是为了让 Get-Uplink 在锁定网卡失效时
       能复用完全相同的挑选逻辑，避免两套判据漂移。 #>
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')
    $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq [System.Net.NetworkInformation.OperationalStatus]::Up }

    $phys = Get-PhysicalIfIndexSet
    $cands = @(foreach ($ni in $nics) {
        if (Test-VirtualNic $ni) { continue }
        $c = New-UplinkCandidate $ni $Family
        if (-not $c) { continue }
        if ($null -ne $phys -and $phys.Count -gt 0 -and ($phys -notcontains $c.IfIndex)) {
            # 物理集合里没有它 → 是没被关键字覆盖的虚拟网卡，跳过
            continue
        }
        $c
    })

    if ($cands.Count -eq 0 -and $null -ne $phys -and $phys.Count -gt 0) {
        # 少数驱动的 Virtual 属性不准（USB 网卡盒、4G/5G 模块、厂商 NDIS 中间层会把物理网卡标成 TRUE），
        # 于是物理集合里查不到它，严格模式空手而归。此时退一步：只靠关键字排除
        # （Tunnel/VPN/TUN/Clash 之类已在上面排掉），并要求真有默认网关。
        $loose = @(foreach ($ni in $nics) {
            if (Test-VirtualNic $ni) { continue }
            $c = New-UplinkCandidate $ni $Family
            if ($c) { $c }
        })
        if ($loose.Count -gt 0) {
            Write-Log ("物理网卡集合（if {0}）里找不到可用上行，退回关键字过滤，候选：{1}。若非预期请用 -UplinkAlias 指定。" -f `
                ($phys -join ', '), (($loose | ForEach-Object { $_.Alias }) -join ', ')) 'WARN'
            $cands = $loose
        }
    }

    if ($cands.Count -le 1) { return $cands[0] }

    # 多块物理网卡都能当上行时才需要 metric：一次批量取，别在候选循环里逐个查
    $metric = @{}
    foreach ($i in (Get-NetIPInterface -AddressFamily $Family -ErrorAction SilentlyContinue)) {
        $metric[[int]$i.ifIndex] = [int]$i.InterfaceMetric
    }
    foreach ($c in $cands) {
        $m = if ($metric.ContainsKey($c.IfIndex)) { $metric[$c.IfIndex] } else { 9999 }
        $c.IfMetric = $m
        $c.Total = $m
    }
    $cands | Sort-Object Total | Select-Object -First 1
}

function Get-UplinkNote {
    <# 锁定网卡失效回退时的一句话说明；正常情况返回 $null。调用方自己决定 Info 还是 Warn、
       以及要不要按状态变化只打一次。 #>
    param($Uplink)
    if ($Uplink -and ($Uplink.PSObject.Properties.Name -contains 'FallbackFrom')) {
        return ("-UplinkAlias 锁定的 '{0}' 当前不可用，已回退自动探测（本次用 '{1}'）" -f $Uplink.FallbackFrom, $Uplink.Alias)
    }
    return $null
}

function Get-DefaultRoute6 {
    <# IPv6 默认路由（::/0）最终由谁赢下。本工具不写这条路由，但它决定「海外 IPv6 是否也经 exit node」——
       这条盲区以前只写在 README 里让用户自查，现在由 verify 直接给结论。
       谁赢以内核答案为准（GetBestRoute2 问一个公网 IPv6 地址），不自己拿度量排序：
       路由度量与接口度量的优先级规则没必要在这里复刻一遍。
       候选路由走 TsRoute 的整表快照：Get-NetRoute -DestinationPrefix '::/0' 本机实测要 10 秒，
       而 Dump 一次只要几十毫秒（表已经进内存，过滤两行而已）。 #>
    param($Uplink6, $Api, $Names)
    $cand = @()
    if ($Api) {
        foreach ($line in $Api::Dump('IPv6')) {
            if (-not $line.StartsWith('::/0|')) { continue }
            $f = $line.Split('|')
            $cand += [pscustomobject]@{ IfIndex = [int]$f[1]; RouteMetric = [int]$f[3] }
        }
    } else {
        # 没有 IP Helper API 的机器（退回 netsh 那档）只能用慢路径，但这条命令一年也跑不了几次
        $cand = @(Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -ErrorAction SilentlyContinue |
            ForEach-Object { [pscustomobject]@{ IfIndex = [int]$_.ifIndex; RouteMetric = [int]$_.RouteMetric } })
    }
    if ($cand.Count -eq 0) {
        return [pscustomobject]@{ Owner = 'none'; Text = '表里没有 ::/0（IPv6 未启用，或默认路由已被清空）' }
    }
    $winIf = -1
    if ($Api) {
        $br = $Api::BestRouteDetail('2606:4700:4700::1111')
        if ($br) { $winIf = [int]($br.Split('|')[0]) }
    } else {
        $r = Find-NetRoute -RemoteIPAddress '2606:4700:4700::1111' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($r) { $winIf = [int]$r.InterfaceIndex }
    }
    $txt = foreach ($row in $cand) {
        $alias = $Names[$row.IfIndex]; if (-not $alias) { $alias = '接口 {0}' -f $row.IfIndex }
        [pscustomobject]@{
            IfIndex = $row.IfIndex
            Text    = '{0}（if {1}，路由度量 {2}）' -f $alias, $row.IfIndex, $row.RouteMetric
        }
    }
    # 胜出者排最前，其余按路由度量跟在「胜」后面：内核答案与度量排序不一致时，文字也不会撒谎
    $first = $txt | Where-Object { $_.IfIndex -eq $winIf } | Select-Object -First 1
    if ($first) { $rest = @($txt | Where-Object { $_.IfIndex -ne $winIf } | Sort-Object Text) }
    else { $rest = @($txt); $first = $rest[0]; $rest = @($rest | Select-Object -Skip 1) }
    $text = if ($rest.Count -gt 0) { '{0} 胜 {1}' -f $first.Text, (($rest | ForEach-Object { $_.Text }) -join '、') } else { $first.Text }

    $owner = 'other'
    if ($winIf -ge 0) {
        $winAlias = $Names[$winIf]
        if ($winAlias -match 'Tailscale') { $owner = 'tailscale' }
        elseif ($Uplink6 -and $winIf -eq [int]$Uplink6.IfIndex) { $owner = 'physical' }
    }
    [pscustomobject]@{ Owner = $owner; Text = $text }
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
    # 先用 Get-Process 快速判断有没有 tailscaled 在跑（毫秒级）；
    # 只有确实在跑时才付 Get-CimInstance 的 1 秒（要拿 CommandLine 只能走 CIM）。
    if (-not (Get-Process -Name 'tailscaled' -ErrorAction SilentlyContinue)) { return @() }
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
    $src = $Uplink.SourceAddress
    if (-not $src) {
        # 老的调用方没带 SourceAddress 时才回退到 CIM 查询（慢）
        $src = (Get-NetIPAddress -InterfaceIndex $Uplink.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    }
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

function Get-UrlBodyV4 {
    <# 只在 IPv4 上取一个 URL 的响应体。
       为什么不用 HttpClient：本机常有公网 IPv6，HttpClient 会优先 AAAA，
       于是「测出口」测到的是 IPv6 那条路 —— 而 tailnetsplit 分的是 IPv4 路由，
       IPv6 默认路由我们从没碰过。端点又多是双栈，回一串 v6 地址，
       旧正则只认 IPv4，结论就成了「没有出口」，纯属自欺。
       这里把 socket 直接绑成 InterNetwork；TLS 仍按原域名做 SNI 与证书校验，安全不打折。
       顺带保住 10013（WSAEACCES）这个错误码 —— killswitch 拦截靠它认。 #>
    param([string]$Url, [int]$TimeoutMs = 4000)

    $u = [Uri]$Url
    $hostName = $u.Host
    $port = if ($u.Port -gt 0) { $u.Port } elseif ($u.Scheme -eq 'https') { 443 } else { 80 }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sock = [System.Net.Sockets.Socket]::new([System.Net.Sockets.AddressFamily]::InterNetwork,
        [System.Net.Sockets.SocketType]::Stream, [System.Net.Sockets.ProtocolType]::Tcp)
    try {
        # 解析也放在 try 里：断网 / DNS 挂掉时这里会抛，函数应该自己兜成 Ok=$false，
        # 不能指望调用方替它接异常
        $addrs = @([System.Net.Dns]::GetHostAddresses($hostName) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
        # 只有 AAAA 的端点：这是「端点选错了」，不是网络不通，要区分开
        if ($addrs.Count -eq 0) { throw [System.Net.Sockets.SocketException]::new(11001) }
        # 用 BeginConnect/WaitOne 而不是 ConnectAsync：.NET Framework（PS 5.1）没有
        # ConnectAsync(IPAddress, int) 这个重载，只有 EndPoint 版本
        $ar = $sock.BeginConnect([System.Net.IPEndPoint]::new($addrs[0], $port), $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            throw [TimeoutException]::new(('连接 {0}:{1} 超时（{2} ms）' -f $addrs[0], $port, $TimeoutMs))
        }
        $sock.EndConnect($ar)
        $stream = [System.Net.Sockets.NetworkStream]::new($sock, $true)
        $stream.ReadTimeout = $TimeoutMs
        $stream.WriteTimeout = $TimeoutMs
        if ($u.Scheme -eq 'https') {
            $ssl = [System.Net.Security.SslStream]::new($stream, $false)
            $ssl.ReadTimeout = $TimeoutMs
            $ssl.WriteTimeout = $TimeoutMs
            $ssl.AuthenticateAsClient($hostName)
            $stream = $ssl
        }
        $path = if ($u.PathAndQuery) { $u.PathAndQuery } else { '/' }
        $req = "GET $path HTTP/1.1`r`nHost: $hostName`r`nUser-Agent: TailnetSplit (verify)`r`n" +
               "Accept: */*`r`nConnection: close`r`n`r`n"
        $bytes = [Text.Encoding]::ASCII.GetBytes($req)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()

        $mem = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 4096
        while ($true) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $mem.Write($buf, 0, $n)
        }
        $raw = $mem.ToArray()
        $sw.Stop()

        # 拆头 / 体：头是 ASCII，体可能 chunked，按字节处理
        $sep = -1
        $scan = [Math]::Min($raw.Length - 3, 65536)
        for ($i = 0; $i -lt $scan; $i++) {
            if ($raw[$i] -eq 13 -and $raw[$i + 1] -eq 10 -and $raw[$i + 2] -eq 13 -and $raw[$i + 3] -eq 10) { $sep = $i; break }
        }
        if ($sep -lt 0) { throw [InvalidOperationException]::new('响应里找不到 HTTP 头结束标记') }
        $head = [Text.Encoding]::ASCII.GetString($raw, 0, $sep)
        if ($head -match '^HTTP/\d\.\d\s+(\d{3})') {
            $code = [int]$Matches[1]
            # 3xx 不跟随：端点都是直连回显服务，真跳了说明这个端点不该再用，
            # 把 Location 一起报出来比闷头跟一根更省事（跟随还要判断「跟到哪去了」）
            if ($code -ge 300 -and $code -lt 400) {
                $loc = ''
                if ($head -match '(?im)^Location:\s*(\S+)') { $loc = ' → ' + $Matches[1] }
                throw [InvalidOperationException]::new(('HTTP {0} 重定向{1}（端点不再直连，已跳过）' -f $code, $loc))
            }
            if ($code -ge 400) { throw [InvalidOperationException]::new(('HTTP {0}' -f $code)) }
        }
        # 没发 Accept-Encoding，正常端点不会压缩；真压了就是乱码，宁可明确报端点不可用
        if ($head -match '(?im)^Content-Encoding:\s*(?!identity)(\S+)') {
            throw [InvalidOperationException]::new(('端点回了 {0} 压缩体（未按约定返回纯文本）' -f $Matches[1]))
        }
        # 注意 New-Object 的第二个位置参数不是表达式，写成 New-Object byte[] [Math]::Max(...)
        # 会被当成参数列表解析（报 op_Subtraction 这种莫名其妙的错），先算好长度再建
        $bodyLen = [Math]::Max(0, $raw.Length - $sep - 4)
        $bodyBytes = New-Object byte[] $bodyLen
        if ($bodyLen -gt 0) { [Array]::Copy($raw, $sep + 4, $bodyBytes, 0, $bodyLen) }
        if ($head -match '(?im)^Transfer-Encoding:\s*chunked') {
            $out = New-Object System.IO.MemoryStream
            $pos = 0
            while ($pos -lt $bodyBytes.Length) {
                $eol = -1
                $lim = [Math]::Min($pos + 64, $bodyBytes.Length - 1)
                for ($i = $pos; $i -lt $lim; $i++) {
                    if ($bodyBytes[$i] -eq 13 -and $bodyBytes[$i + 1] -eq 10) { $eol = $i; break }
                }
                if ($eol -lt 0) { break }
                $lenTxt = [Text.Encoding]::ASCII.GetString($bodyBytes, $pos, $eol - $pos).Split(';')[0].Trim()
                $len = 0
                if (-not [int]::TryParse($lenTxt, [System.Globalization.NumberStyles]::HexNumber, $null, [ref]$len)) { break }
                $pos = $eol + 2
                if ($len -le 0) { break }
                if ($pos + $len -gt $bodyBytes.Length) { $len = $bodyBytes.Length - $pos }
                if ($len -gt 0) { $out.Write($bodyBytes, $pos, $len) }
                $pos += $len + 2
            }
            $bodyBytes = $out.ToArray()
        }
        return [pscustomobject]@{
            Ok    = $true
            Body  = [Text.Encoding]::UTF8.GetString($bodyBytes)
            Ms    = [int]$sw.Elapsed.TotalMilliseconds
            Error = ''
        }
    } catch {
        $sw.Stop()
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        $msg = $e.Message
        $code = 0
        if ($e -is [System.Net.Sockets.SocketException]) { $code = $e.NativeErrorCode }
        # 10013 = WSAEACCES：tailscaled 的 WFP 规则按这个码拦物理链路
        if ($code -eq 10013 -or $msg -match '10013|forbidden by its access permissions') { $msg = 'blocked — ' + $msg }
        return [pscustomobject]@{ Ok = $false; Body = ''; Ms = [int]$sw.Elapsed.TotalMilliseconds; Error = $msg }
    } finally {
        if ($sock) { $sock.Dispose() }
    }
}

function Get-PublicEgress {
    <# 实测「从这个方向出去，公网看到的是谁」。
       刻意不绑源地址：让内核按路由表决定，测出来的才是真实结果。
         国内方向 -> 打国内 IP 上的查询服务 -> 命中国内路由 -> 物理链路
         海外方向 -> 打海外查询服务         -> 走默认路由   -> exit node
       探针一律走 IPv4（Get-UrlBodyV4）：分流分的是 IPv4 路由，IPv6 默认路由我们从没碰过，
       拿 IPv6 的出口 IP 判「exit node 有没有接管」，结论必然是错的。
       端点按「先 A-only、后双栈」排，双栈的只在前面都失败时兜底。 #>
    param([ValidateSet('Domestic', 'Foreign')][string]$Kind, [int]$TimeoutMs = 4000)

    $uris = if ($Kind -eq 'Domestic') {
        # ip.3322.net：A-only 的老回显服务（实测 700ms 上下），当主力。
        # myip.ipip.net 是双栈、走 CDN，实测解析可能落到境外节点，只能排第二当备用 ——
        # 排第一时这个「国内」探针会从 exit node 出去，结论自相矛盾。
        @('http://ip.3322.net', 'https://myip.ipip.net')
    } else {
        # ipv4.icanhazip.com 只有 A 记录，天然不可能走 IPv6；api.ipify.org 也是 A-only，
        # 但国内直连实测被重置，只当第二顺位；ifconfig.me 双栈，垫底。
        @('https://ipv4.icanhazip.com', 'https://api.ipify.org', 'https://ifconfig.me/ip')
    }

    $errs = New-Object System.Collections.Generic.List[string]
    foreach ($u in $uris) {
        $r = $null
        try {
            $r = Get-UrlBodyV4 -Url $u -TimeoutMs $TimeoutMs
        } catch {
            $errs.Add(('{0}: {1}' -f $u, $_.Exception.Message))
            continue
        }
        if (-not $r.Ok) {
            $errs.Add(('{0}: {1}' -f $u, $r.Error))
            # 被 WFP 拦了：换端点也是同样结果，不必再等一串超时
            if ($r.Error -like 'blocked*') { break }
            continue
        }
        if ($r.Body -match '((?:\d{1,3}\.){3}\d{1,3})') {
            return [pscustomobject]@{
                Kind = $Kind; Ok = $true; Ip = $Matches[1]; Via = $u
                Ms = $r.Ms; Error = ''
            }
        }
        $t = ($r.Body -replace '\s+', ' ').Trim()
        if ($t.Length -gt 60) { $t = $t.Substring(0, 60) }
        if ($t -match ':') {
            $errs.Add(('{0}: 端点回的是 IPv6（{1}）' -f $u, $t))
        } else {
            $errs.Add(('{0}: 返回里没有 IPv4（{1}）' -f $u, $t))
        }
    }
    # 每个端点的失败原因都留着：只报最后一个，会把「主端点早就挂了」这条关键信息吃掉
    $errTxt = if ($errs.Count -gt 0) { $errs -join '；' } else { '没有可用的查询端点' }
    return [pscustomobject]@{
        Kind = $Kind; Ok = $false; Ip = ''; Via = ($uris -join ', '); Ms = 0; Error = $errTxt
    }
}

# ---------------------------------------------------------------- 路由读写

# 路由读写走 IP Helper API（lib\TsRouteApi.cs），不再用 netsh -f。
# 原因：netsh 每条路由都要过一次命令行解析，实测 3.2 ms/条，6115 条要 20 s；
#       P/Invoke 直接进内核后写 6115 条 1.5 s、删 0.85 s、读整表 0.06 s。
#       -LegacyNetsh 可退回老路径（命令行逐条），并用 Get-NetRoute / Find-NetRoute 读表。
$script:RouteApi     = $null
$script:RouteApiTried = $false
$script:RouteApiPath = Join-Path $Root 'lib\TsRouteApi.cs'
# 把 C# 编译结果缓存成 DLL：Add-Type 每次重新编译要 2.6 秒，
# 加载已编译的 DLL 只要几十毫秒。文件名带 PowerShell 大版本，因为 5.1 和 7 的 CLR 不通用。
$script:RouteApiDll  = Join-Path $StateDir ("TsRouteApi.ps{0}.dll" -f $PSVersionTable.PSVersion.Major)

function Get-RouteApi {
    <# 惰性加载并缓存；失败返回 $null，调用方退回 netsh #>
    if ($script:RouteApiTried) { return $script:RouteApi }
    $script:RouteApiTried = $true
    if ($LegacyNetsh) { return $null }
    try {
        if (-not ('TsRoute' -as [type])) {
            if (-not (Test-Path -LiteralPath $script:RouteApiPath)) { throw "缺少 $script:RouteApiPath" }
            if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }

            $needBuild = $true
            if (Test-Path -LiteralPath $script:RouteApiDll) {
                $dllTime = (Get-Item -LiteralPath $script:RouteApiDll).LastWriteTimeUtc
                $csTime  = (Get-Item -LiteralPath $script:RouteApiPath).LastWriteTimeUtc
                if ($dllTime -ge $csTime) { $needBuild = $false }
            }

            if ($needBuild) {
                $built = $false
                try {
                    # -OutputAssembly 只编译落盘、不加载类型，所以下面还要再 Add-Type 一次
                    Add-Type -Path $script:RouteApiPath -OutputAssembly $script:RouteApiDll -ErrorAction Stop
                    $built = $true
                } catch { }
                if ($built) {
                    Add-Type -Path $script:RouteApiDll -ErrorAction Stop
                } else {
                    # 写 DLL 失败（目录只读/文件被占用/被杀软锁）不影响功能，退回内存编译
                    Add-Type -Path $script:RouteApiPath -ErrorAction Stop
                }
            } else {
                try {
                    Add-Type -Path $script:RouteApiDll -ErrorAction Stop
                } catch {
                    # DLL 被截断 / 被杀软隔离 / CLR 换代读不了：删掉重编一次。
                    # 不做这件事的后果是「每次运行都加载失败 → 永久退化成 netsh（慢 15 倍）」，
                    # 而且从时间戳看 DLL 比 .cs 新，永远不会触发重编。
                    Write-Log ("缓存的 {0} 无法加载（{1}），删除后从源码重编一次。" -f `
                        (Split-Path -Leaf $script:RouteApiDll), $_.Exception.Message) 'WARN'
                    Remove-Item -LiteralPath $script:RouteApiDll -Force -ErrorAction SilentlyContinue
                    Add-Type -Path $script:RouteApiPath -OutputAssembly $script:RouteApiDll -ErrorAction SilentlyContinue
                    Add-Type -Path $script:RouteApiDll -ErrorAction Stop
                }
            }
        }
        $script:RouteApi = [TsRoute]
    } catch {
        Write-Log ("IP Helper API 不可用（{0}），本次退回 netsh，会慢很多。" -f $_.Exception.Message) 'WARN'
        $script:RouteApi = $null
    }
    $script:RouteApi
}

function Get-ExtraPrefixes {
    <# 读一份「补充网段」清单（不含 cn-v4 / cn-v6）。文件缺失时返回空数组，由调用方决定怎么提示。
       微信系与 Phone Link 共用这一个读取口径：两份清单的格式、过滤规则、去重方式必须一致，
       否则 apply 写进去的、status 数出来的、verify 核对的三处会各说各话。 #>
    param(
        [string]$File,
        [ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4'
    )
    if (-not (Test-Path -LiteralPath $File)) { return @() }
    $pat = if ($Family -eq 'IPv4') { '^[0-9.]+/\d{1,3}$' } else { '^[0-9a-fA-F:.]+/\d{1,3}$' }
    @(Get-Content -LiteralPath $File | ForEach-Object { $_.Trim() } | Where-Object { $_ -match $pat } | Select-Object -Unique)
}

function Get-WechatExtra {
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')
    $file = if ($Family -eq 'IPv4') { $script:WechatExtraFile } else { $script:WechatExtraV6File }
    Get-ExtraPrefixes -File $file -Family $Family
}

function Get-PhoneLinkExtra {
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')
    $file = if ($Family -eq 'IPv4') { $script:PhoneLinkExtraFile } else { $script:PhoneLinkExtraV6File }
    Get-ExtraPrefixes -File $file -Family $Family
}

function Get-SavedState {
    <# 读 state.json；不存在或内容坏掉都返回 $null，由调用方决定怎么兜底 #>
    if (-not (Test-Path -LiteralPath $script:StateFile)) { return $null }
    try { return Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json } catch { return $null }
}

function Test-IncludeWechat {
    <# 这次运行是否把微信系补充网段并入国内清单。
       优先级：显式 -IncludeWechat / -IncludeWechat:$false > state.json 里上次的记录 > 默认关闭。
       注意判据不是「清单文件在不在」—— 文件随仓库一直发布，是否启不启用是用户的选择。 #>
    if ($script:IncludeWechatExplicit) { return [bool]$script:IncludeWechatValue }
    $s = Get-SavedState
    if ($s -and ($s.PSObject.Properties.Name -contains 'includeWechat')) { return [bool]$s.includeWechat }
    return $false
}

function Test-IncludePhoneLink {
    <# 这次运行是否把 Phone Link 补充网段并入国内清单。判据与优先级与微信系完全同构：
       显式 -IncludePhoneLink / :$false > state.json 的 includePhoneLink > 默认关闭。
       两个开关各自独立判断、各自记账 —— 关掉其中一个不许动另一个已经写进去的路由。 #>
    if ($script:IncludePhoneLinkExplicit) { return [bool]$script:IncludePhoneLinkValue }
    $s = Get-SavedState
    if ($s -and ($s.PSObject.Properties.Name -contains 'includePhoneLink')) { return [bool]$s.includePhoneLink }
    return $false
}

function Get-CnPrefixes {
    param(
        [ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4',
        # 是否叠加微信系补充网段。默认不加：主体是国家级 CN 段，补充清单是特定 App 的快照，
        # 要不要用由调用方（即用户的 -IncludeWechat）决定。
        [switch]$IncludeWechat,
        # 是否叠加 Phone Link 补充网段，口径同上（-IncludePhoneLink）。
        [switch]$IncludePhoneLink
    )
    $file = if ($Family -eq 'IPv4') { $script:V4File } else { $script:V6File }
    if (-not (Test-Path -LiteralPath $file)) { throw "缺少数据文件 $file，先跑 tools\update-cn-list.ps1" }
    $prefixes = @(Get-Content -LiteralPath $file | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9a-fA-F:.]+/\d{1,3}$' })
    # 只有显式启用时才合并：apply 写、remove 摘、verify 数必须走同一个判断，
    # 否则会出现「写进去了 verify 不认」，或者「关掉了却摘不掉」。
    if ($IncludeWechat) {
        $extra = @(Get-WechatExtra $Family)
        if ($extra.Count -gt 0) { $prefixes = @($prefixes + $extra | Select-Object -Unique) }
    }
    if ($IncludePhoneLink) {
        $extra = @(Get-PhoneLinkExtra $Family)
        if ($extra.Count -gt 0) { $prefixes = @($prefixes + $extra | Select-Object -Unique) }
    }
    $prefixes
}

function Get-RouteTable {
    <# 前缀 -> { IfIndex, NextHop, Metric }。同一前缀有多条时保留度量最小的（等价于系统选路优先级） #>
    param([ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4')

    $api = Get-RouteApi
    if ($api) {
        $table = @{}
        foreach ($line in $api::Dump($Family)) {
            $f = $line.Split('|')
            $m = [int]$f[3]
            $cur = $table[$f[0]]
            if ($null -eq $cur -or $m -lt $cur.Metric) {
                $table[$f[0]] = [pscustomobject]@{ IfIndex = [int]$f[1]; NextHop = $f[2]; Metric = $m }
            }
        }
        return $table
    }

    $table = @{}
    foreach ($r in (Get-NetRoute -AddressFamily $Family -ErrorAction SilentlyContinue)) {
        $table[$r.DestinationPrefix] = $r
    }
    $table
}

function Test-DefaultRouteOn {
    <# 指定接口是否持有该地址族的默认路由。exit node 开着时 0.0.0.0/0 会有两条（物理网卡 + Tailscale），
       所以按前缀查 hashtable 会随机命中一条，这里改成扫全部行。 #>
    param(
        [ValidateSet('IPv4', 'IPv6')][string]$Family = 'IPv4',
        [int]$IfIndex
    )
    $target = if ($Family -eq 'IPv4') { '0.0.0.0/0' } else { '::/0' }
    $api = Get-RouteApi
    if ($api) {
        foreach ($line in $api::Dump($Family)) {
            $f = $line.Split('|')
            if ($f[0] -eq $target -and [int]$f[1] -eq $IfIndex) { return $true }
        }
        return $false
    }
    $r = Get-NetRoute -AddressFamily $Family -DestinationPrefix $target -ErrorAction SilentlyContinue |
         Where-Object { [int]$_.ifIndex -eq $IfIndex }
    [bool]$r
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
    # 补充清单只在启用时才算数：没启用却把它算进指纹，等于「换了个用不到的文件就触发重算」。
    $incWx = Test-IncludeWechat
    if ($incWx) {
        if (Test-Path -LiteralPath $script:WechatExtraFile) { $h += (Get-Item $script:WechatExtraFile).LastWriteTimeUtc.Ticks }
        if (Test-Path -LiteralPath $script:WechatExtraV6File) { $h += (Get-Item $script:WechatExtraV6File).LastWriteTimeUtc.Ticks }
    }
    # Phone Link 补充清单同一条规矩：开关关着时，它刷没刷新都不该让 watch 重算。
    $incPl = Test-IncludePhoneLink
    if ($incPl) {
        if (Test-Path -LiteralPath $script:PhoneLinkExtraFile) { $h += (Get-Item $script:PhoneLinkExtraFile).LastWriteTimeUtc.Ticks }
        if (Test-Path -LiteralPath $script:PhoneLinkExtraV6File) { $h += (Get-Item $script:PhoneLinkExtraV6File).LastWriteTimeUtc.Ticks }
    }
    $v4i = if ($V4) { $V4.IfIndex } else { 'none' }
    $v4h = if ($V4) { Format-NextHop $V4.NextHop } else { 'none' }
    $v6i = if ($V6) { $V6.IfIndex } else { 'none' }
    $v6h = if ($V6) { Format-NextHop $V6.NextHop } else { 'none' }
    # 末尾两个补充开关的状态都要进指纹：切换任一开关本身也必须让指纹变，
    # 否则 watch 会以为「没变化」不重算，用户切完开关要等下一次拓扑变化才生效。
    '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}' -f `
        $v4i, $v4h, $v6i, $v6h, $Ts.ExitNodeId, [int]$Ts.ExitNodeOn, $h, (Get-Date).Date.Ticks, [int]$incWx, [int]$incPl
}

function Test-GatewayReachable {
    <# 800ms 超时的 ICMP 探测。代替 Test-Connection -Count 1（被拦时要等 4 秒）。
       IPv6 link-local 网关不带 zone id 时 Ping 会失败，这里补上出接口索引。 #>
    param([string]$Address, [int]$IfIndex = 0)
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    $target = $Address
    if ($Address.Contains(':') -and -not $Address.Contains('%') -and $IfIndex -gt 0) {
        $target = '{0}%{1}' -f $Address, $IfIndex
    }
    $ping = $null
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $reply = $ping.Send($target, 800)
        return ($null -ne $reply -and $reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
    } catch {
        return $false
    } finally {
        if ($ping) { $ping.Dispose() }
    }
}

function Invoke-Apply {
    <# 锁在函数边界上拿，核心逻辑一行都不用改。
       为什么必须有锁：watch 每 30 秒一轮，用户随时可能在另一个终端 apply / setup / on。
       两个进程同时「读表 → 算差量 → 写表 → 落盘 state」，结果就是 state 记 A、路由表是 B，
       之后 remove / verify 全按错误的账本干活。 #>
    param([switch]$Quiet)
    if ($DryRun) { Invoke-ApplyCore -Quiet:$Quiet; return }
    $lk = Enter-StateLock
    if (-not $lk) {
        if ($Quiet) {
            Write-Log '另一个进程正在写路由，本轮跳过（下一轮再看）。' 'INFO'
            return
        }
        # 交互命令：让一下正在跑的 watch，两秒还拿不到就明确报错，别静默不干活
        $lk = Enter-StateLock -WaitSeconds 2
        if (-not $lk) {
            # 先在日志里留痕再抛：否则控制台只有一段 PowerShell 异常块，日志里一条都没有，事后无从查起
            Write-Log '另一个进程正在写入（state\.lock 被占用），本次未改动任何路由。' 'ERROR'
            throw '另一个进程正在写入（state\.lock 被占用），稍后重试。'
        }
    }
    try { Invoke-ApplyCore -Quiet:$Quiet } finally { Exit-StateLock $lk }
}

function Invoke-ApplyCore {
    param([switch]$Quiet)

    $ts = Get-TailscaleState
    $v4 = Get-Uplink IPv4
    $v6 = Get-Uplink IPv6

    # 锁定的网卡失效、已回退自动探测：每个进程只提示一次（watch 另有按状态变化的提示）。
    $fbNote = Get-UplinkNote $v4
    if ($fbNote -and -not $script:UplinkFallbackLogged) {
        Write-Log ("上行回退：{0}；换回原网卡会自动恢复。" -f $fbNote) 'WARN'
        $script:UplinkFallbackLogged = $true
    }

    if (-not $v4) { throw '找不到物理上行网卡（有默认路由、且不是 Tailscale/虚拟网卡）' }

    if (Test-Paused) {
        throw '总开关处于 off（state\PAUSED），apply 已拒绝。要重新启用请先跑 tailnetsplit.ps1 on。'
    }

    # 写之前先确认这块网卡确实是当前 IPv4 默认路由的持有者，否则写进去就是黑洞（下面复用已读到的整表，不额外查）
    # 用 .NET Ping 带 800ms 超时：Test-Connection -Count 1 在 ICMP 被拦时要干等 4 秒（实测），
    # 而这个探测只是"给个提示"，不值得为它多花 4 秒。
    if (-not (Test-GatewayReachable $v4.NextHop)) {
        Write-Log ("注意：ping 不通网关 {0}（ICMP 可能被禁）。若写完后国内全黑，先跑 off。" -f $v4.NextHop) 'WARN'
    }

    # 防呆 1 / R3：没开 exit node 时国内流量本来就走本地，这 6115 条纯属污染路由表。
    # 只有 Tailscale 明确在跑（读到了状态）才拦；读不到状态时只警告 ——
    # 免得把「tailscale 命令超时」误判成「没开 exit node」。
    $forcedThisRound = $false
    if (-not $ts.ExitNodeOn) {
        if ($ts.Running) {
            if ($Force) {
                Write-Log '当前没有启用 exit node，但指定了 -Force，仍继续写（之后不会自动摘除）。' 'WARN'
                $forcedThisRound = $true
            } else {
                $prevSt = Get-SavedState
                if ($prevSt -and $prevSt.forced) {
                    # -Force 铺的路在「当前拓扑」内不被自动摘：否则用户显式要的东西被下一轮 watch 悄悄撤掉。
                    # 记忆只活到 exit node 重新启用 / off / remove 为止（那两处会清掉 forced）。
                    if (-not $Quiet) {
                        Write-Log '当前没有启用 exit node，但这些路由是上次 -Force 显式铺的，保持不动（exit node 重新启用或跑 off 后自然清掉）。' 'INFO'
                    }
                    return
                }
                Invoke-PauseByExitNode -Quiet:$Quiet
                return
            }
        } else {
            Write-Log '读不到 Tailscale 状态（服务没在跑？），无法确认 exit node；继续写，若异常先跑 off。' 'WARN'
        }
    }

    # 防呆 2：路由写对了，但国内域名没有单独分流 —— 会被解析到海外边缘，站点照样绕到 exit node。
    # 注意：accept-dns 保持 true 是正常状态（海外域名靠 Tailscale 的 catch-all 才干净），
    # 所以判据不是 DnsOn，而是「有没有国内域名 NRPT 规则」。
    if (-not $Quiet) {
        $cnRuleCount = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like ($script:CnRulePrefix + '*') }).Count
        if ($cnRuleCount -eq 0) {
            Write-Log '提示：国内域名未单独分域，会解析到海外边缘、站点仍经 exit node 访问（较慢）。这是默认取舍；需要国内解析时显式跑 dns-domestic（223.5.5.5 单点风险见仓库 docs/dns.md）。' 'INFO'
        }
    }

    $ks = Get-KillswitchProcess
    $bypass = Test-EgressBypass -Uplink $v4
    if ($ks.Count -gt 0 -or $bypass.State -eq 'blocked') {
        if ($DryRun) {
            Write-Log ('预演：检测到 killswitch 拦截（{0}），正式执行时会先自动解锁，再写路由。' -f $bypass.State) 'WARN'
        } elseif ($Force) {
            Write-Log '检测到 killswitch，但指定了 -Force，直接写路由（国内流量仍会被拦，等于白写）。' 'WARN'
        } else {
            # 防呆 3：顺序记反（先 apply 后 unlock）不该变成一堆 ERROR 让人以为工具坏了。
            # apply 的本意就是让分流真正生效，既然拦着，就顺手解开再继续 —— 用户不必记住顺序。
            Write-Log ("检测到 killswitch 拦截（{0}），自动解锁后再写路由…" -f $bypass.State) 'WARN'
            Invoke-Unlock
            $bypass = Test-EgressBypass -Uplink $v4
            if ($bypass.State -ne 'ok') {
                Write-Log ("自动解锁后自检仍为 {0}（{1}）。" -f $bypass.State, $bypass.Detail) 'ERROR'
                Write-Log '  拦截不是来自 /firewall 子进程，unlock 解不掉。两条路：' 'ERROR'
                Write-Log '    a) 打补丁 patches\tailscale-allow-non-default-routes.patch 并重编（永久生效）' 'ERROR'
                Write-Log '    b) 排查其它 VPN / 安全软件注入的 WFP 规则' 'ERROR'
                throw 'killswitch 无法解除，已中止（未写任何路由）。'
            }
            Write-Log '自动解锁成功，继续写路由。'
        }
    }

    $api = Get-RouteApi
    # 补充网段默认不并入：开关由 -IncludeWechat / -IncludePhoneLink 与 state.json 决定。
    # 两个来源各自独立：微信系（腾讯）与 Phone Link（微软云端），各自开关、各自记账，
    # 关掉一方时只能摘自己那批，不许碰另一方的路由。
    $incWx = Test-IncludeWechat
    $incPl = Test-IncludePhoneLink
    $all4 = @(Get-CnPrefixes IPv4 -IncludeWechat:$incWx -IncludePhoneLink:$incPl)
    $all6 = @()
    if ($v6) { $all6 = @(Get-CnPrefixes IPv6 -IncludeWechat:$incWx -IncludePhoneLink:$incPl) }
    $hop4 = Format-NextHop $v4.NextHop
    # 删旧路由用的 IPv6 候选：没有 IPv6 上行时 $all6 是空数组，但磁盘上的 CN v6 清单仍在，
    # 得照样取出来，否则上一轮写进去的路由一条也删不掉。
    $del6 = if ($all6.Count -gt 0) { $all6 } else { @(Get-CnPrefixes IPv6 -IncludeWechat:$incWx -IncludePhoneLink:$incPl) }

    if (-not (Test-DefaultRouteOn -Family IPv4 -IfIndex ([int]$v4.IfIndex))) {
        Write-Log ("注意：{0} 不是当前 IPv4 默认路由的持有者。确认它是正确的上行，否则用 -UplinkAlias 指定。" -f $v4.Alias) 'WARN'
    }

    $plan = @{ IPv4 = @(); IPv6 = @() }
    if ($api) {
        # 一条快照就算出差量，不需要逐条查表
        $plan.IPv4 = @($api::Missing([string[]]$all4, 'IPv4', [int]$v4.IfIndex, $hop4))
        if ($v6) { $plan.IPv6 = @($api::Missing([string[]]$all6, 'IPv6', [int]$v6.IfIndex, (Format-NextHop $v6.NextHop))) }
    } else {
        $table4 = Get-RouteTable IPv4
        foreach ($p in $all4) {
            $cur = $table4[$p]
            if ($cur -and [int]$cur.IfIndex -eq $v4.IfIndex -and (Format-NextHop $cur.NextHop) -eq $hop4) { continue }
            $plan.IPv4 += $p
        }
        if ($v6) {
            $table6 = Get-RouteTable IPv6
            foreach ($p in $all6) {
                $cur = $table6[$p]
                if ($cur -and [int]$cur.IfIndex -eq $v6.IfIndex -and (Format-NextHop $cur.NextHop) -eq (Format-NextHop $v6.NextHop)) { continue }
                $plan.IPv6 += $p
            }
        }
    }

    Write-Log ("上行: {0} (if {1}) gw={2}；待写入 国内 IPv4 路由 {3} 条 / IPv6 路由 {4} 条" -f `
        $v4.Alias, $v4.IfIndex, $v4.NextHop, $plan.IPv4.Count, $plan.IPv6.Count)

    if ($DryRun) {
        $plan.IPv4 | Select-Object -First 5 | ForEach-Object { Write-Log "  [dry-run] ipv4 add route $_ -> $($v4.NextHop)" }
        $plan.IPv6 | Select-Object -First 5 | ForEach-Object { Write-Log "  [dry-run] ipv6 add route $_ -> $($v6.NextHop)" }
        return
    }
    # 早退不能放在清理之前：如果这一轮只需要「删掉上一轮指向旧上行的路由」而没有新增，
    # $plan 两族都是 0，一早就 return 掉，清理段永远轮不到执行
    # （实测：从有 IPv6 的网络换到没有 IPv6 的网络，state 里的旧 uplink6 会一直留着）。
    $stale = $false

    # 网关 / 网卡变了的话，必须先把上一轮写进去的旧路由摘掉再写：
    # CreateIpForwardEntry2 对「同一前缀 + 同一网卡、只是下一跳不同」返回 5010（已存在），
    # 它不会改写。于是 apply 会一直显示 0/4310，而旧路由全指着已经失效的网关 —— 换个 Wi-Fi 就中招。
    if ($api) {
        $prev = $null
        if (Test-Path -LiteralPath $script:StateFile) {
            try { $prev = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json } catch { }
        }
        if ($prev) {
            # 上一轮记下的补充网段：开关关掉、或清单刷新变小之后，这些前缀已经不在当前清单里，
            # $all4/$all6 里找不到它们，只能按 state 的记录单独摘 —— 否则会静默留在路由表里。
            # 两个来源分开读：关掉 Phone Link 时按 phoneLinkExtra* 摘，不许连带微信那批。
            $prevSrc = @(
                [pscustomobject]@{
                    Name  = '微信'
                    Prev4 = @(if ($prev.extra4) { @($prev.extra4) } else { @() })
                    Prev6 = @(if ($prev.extra6) { @($prev.extra6) } else { @() })
                }
                [pscustomobject]@{
                    Name  = 'Phone Link'
                    Prev4 = @(if ($prev.phoneLinkExtra4) { @($prev.phoneLinkExtra4) } else { @() })
                    Prev6 = @(if ($prev.phoneLinkExtra6) { @($prev.phoneLinkExtra6) } else { @() })
                }
            )
            $prevExtra4 = @($prevSrc | ForEach-Object { $_.Prev4 } | Select-Object -Unique)
            $prevExtra6 = @($prevSrc | ForEach-Object { $_.Prev6 } | Select-Object -Unique)
            $dead4 = @($all4 + $prevExtra4 | Select-Object -Unique)
            $dead6 = @($del6 + $prevExtra6 | Select-Object -Unique)
            $handled = @{}
            foreach ($fam in @('IPv4', 'IPv6')) {
                $old = if ($fam -eq 'IPv4') { $prev.uplink4 } else { $prev.uplink6 }
                $new = if ($fam -eq 'IPv4') { $v4 } else { $v6 }
                # 只要求「旧上行存在」：$new 为空恰恰是最需要清理的情形 —— 从有 IPv6 的网络
                # 换到没有 IPv6 的网络（换 Wi-Fi、换酒店、开热点）时，上一轮写进去的几千条
                # IPv6 路由会继续指着已经不在的网关，而 $all6 在没有 IPv6 上行时是空数组，
                # 所以这里必须现取清单，否则「先摘旧路由」这段会被 Count 判空直接跳过。
                if (-not $old) { continue }
                if ($new -and [int]$old.IfIndex -eq [int]$new.IfIndex -and
                    (Format-NextHop $old.NextHop) -eq (Format-NextHop $new.NextHop)) { continue }
                $stale = $true
                $list = if ($fam -eq 'IPv4') { $dead4 } else { $dead6 }
                if ($list.Count -eq 0) { continue }
                $msg = ''
                $n = $api::DeleteMany([string[]]$list, $fam, [int]$old.IfIndex, (Format-NextHop $old.NextHop), [ref]$msg)
                $handled[$fam] = $true
                if ($new) {
                    Write-Log ("上行变了（{0}：if {1} gw {2} → if {3} gw {4}），先摘旧路由 {5} 条{6}" -f `
                        $fam, $old.IfIndex, $old.NextHop, $new.IfIndex, $new.NextHop, $n, $(if ($msg) { "（$msg）" } else { '' })) 'INFO'
                } else {
                    Write-Log ("上行消失（{0}：if {1} gw {2} 已不可用），先摘旧路由 {3} 条{4}；本轮不再写 {0}" -f `
                        $fam, $old.IfIndex, $old.NextHop, $n, $(if ($msg) { "（$msg）" } else { '' })) 'INFO'
                }
            }

            # 开关从「开」切回「关」、或补充清单刷新变小：这些前缀已不在当前清单里，
            # 上面的「上行变了」也不会碰它们（上行没变时那段直接 continue）。
            # 这是「关掉就必须摘干净」的那一步，否则 ssh 不报错、路由却一直在。
            # 按来源分别摘：关 Phone Link 只摘 phoneLinkExtra*，微信那批要原样留着。
            if (-not $handled['IPv4']) {
                foreach ($s in $prevSrc) {
                    $drop4 = @($s.Prev4 | Where-Object { $all4 -notcontains $_ })
                    if ($drop4.Count -eq 0) { continue }
                    $msg = ''
                    $n = $api::DeleteMany([string[]]$drop4, 'IPv4', [int]$v4.IfIndex, $hop4, [ref]$msg)
                    Write-Log ("补充网段收窄（IPv4 / {0}）：摘掉 {1} 条已不在清单里的路由{2}" -f `
                        $s.Name, $n, $(if ($msg) { "（$msg）" } else { '' })) 'INFO'
                    $stale = $true
                }
            }
            if ($v6 -and -not $handled['IPv6']) {
                foreach ($s in $prevSrc) {
                    $drop6 = @($s.Prev6 | Where-Object { $all6 -notcontains $_ })
                    if ($drop6.Count -eq 0) { continue }
                    $msg = ''
                    $n = $api::DeleteMany([string[]]$drop6, 'IPv6', [int]$v6.IfIndex, (Format-NextHop $v6.NextHop), [ref]$msg)
                    Write-Log ("补充网段收窄（IPv6 / {0}）：摘掉 {1} 条已不在清单里的路由{2}" -f `
                        $s.Name, $n, $(if ($msg) { "（$msg）" } else { '' })) 'INFO'
                    $stale = $true
                }
            }
        }
    }

    if ($plan.IPv4.Count -eq 0 -and $plan.IPv6.Count -eq 0 -and -not $stale) {
        Write-Log '路由已是最新，无需变更。'
        return
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($api) {
        if ($plan.IPv4.Count -gt 0) {
            Write-Log ("  IPv4 写入：{0}" -f $api::AddMany([string[]]$plan.IPv4, [int]$v4.IfIndex, $hop4))
        }
        if ($v6 -and $plan.IPv6.Count -gt 0) {
            Write-Log ("  IPv6 写入：{0}" -f $api::AddMany([string[]]$plan.IPv6, [int]$v6.IfIndex, (Format-NextHop $v6.NextHop)))
        }
    } else {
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
        Invoke-NetshRoutes -Commands $cmds.ToArray()
    }
    $sw.Stop()

    # 复检改成「对整份清单核对」，不只是核对本次新增的那些：
    # 只查差量会漏掉「上轮写残了、这轮不在差量里」的路由。
    # 老实现单次 Find-NetRoute 要 540ms（大表），只能抽 35 条；现在整表快照 60ms，4288 条全查。
    $ok4 = 0; $ok6 = 0
    if ($api) {
        if ($all4.Count -gt 0) { $ok4 = $api::CountMatching([string[]]$all4, 'IPv4', [int]$v4.IfIndex, $hop4) }
        if ($v6 -and $all6.Count -gt 0) { $ok6 = $api::CountMatching([string[]]$all6, 'IPv6', [int]$v6.IfIndex, (Format-NextHop $v6.NextHop)) }
    } else {
        if ($all4.Count -gt 0) {
            $chk4 = Get-RouteTable IPv4
            $ok4 = @($all4 | Where-Object {
                $r = $chk4[$_]
                $r -and ([int]$r.IfIndex -eq [int]$v4.IfIndex) -and ((Format-NextHop $r.NextHop) -eq $hop4)
            }).Count
        }
        if ($v6 -and $all6.Count -gt 0) {
            $chk6 = Get-RouteTable IPv6
            $ok6 = @($all6 | Where-Object {
                $r = $chk6[$_]
                $r -and ([int]$r.IfIndex -eq [int]$v6.IfIndex) -and ((Format-NextHop $r.NextHop) -eq (Format-NextHop $v6.NextHop))
            }).Count
        }
    }
    $bad = ($all4.Count - $ok4) + ($all6.Count - $ok6)
    $level = if ($bad -eq 0) { 'INFO' } else { 'WARN' }
    # 两个补充来源各报一句：上面的数字是「本次实际口径」的合计数，不标出来就分不清多出来的几条是谁的。
    $wxPart = if ($incWx) {
        '已启用（v4 {0} / v6 {1} 条，已并入上面的数字）' -f @(Get-WechatExtra IPv4).Count, @(Get-WechatExtra IPv6).Count
    } else { '未启用' }
    $plPart = if ($incPl) {
        '已启用（v4 {0} / v6 {1} 条，已并入上面的数字）' -f @(Get-PhoneLinkExtra IPv4).Count, @(Get-PhoneLinkExtra IPv6).Count
    } else { '未启用' }
    $extraNote = '；微信补充：{0}；Phone Link 补充：{1}' -f $wxPart, $plPart
    Write-Log ("写入完成：IPv4 {0}/{1} 条已生效，IPv6 {2}/{3} 条已生效（全量核对，失败 {4} 条），写入耗时 {5:N1}s{6}{7}" -f `
        $ok4, $all4.Count, $ok6, $all6.Count, $bad, $sw.Elapsed.TotalSeconds,
        $(if ($api) { '' } else { '（netsh 回退模式）' }), $extraNote) $level
    if ($bad -gt 0) { Write-Log '  有路由没写进去：多半是网关不可达或权限不足。可重跑 apply（幂等，只补差量）。' 'WARN' }

    $newState = [pscustomobject]@{
        appliedAt  = (Get-Date).ToString('o')
        uplink4    = $v4
        uplink6    = $v6
        planned4   = $plan.IPv4.Count
        planned6   = $plan.IPv6.Count
        total4     = $all4.Count
        total6     = $all6.Count
        verified4  = $ok4
        verified6  = $ok6
        killswitch = ($ks.Count -gt 0)
        mode       = $(if ($api) { 'api' } else { 'netsh' })
        # 开关状态必须落盘：之后 setup / apply / watch / task-install 没带开关时按它执行。
        includeWechat = [bool]$incWx
        # 只在启用时记录补充网段。轮次从「开」切到「关」时，上面的清理段已经把旧路由摘掉了，
        # 这里记空才是真状态；继续记着会让 remove 去删一批本来就不该在表里的前缀。
        extra4     = @(if ($incWx) { Get-WechatExtra IPv4 } else { @() })
        extra6     = @(if ($incWx) { Get-WechatExtra IPv6 } else { @() })
        # Phone Link 的段单独一项记账，与微信那批互不覆盖：关掉其中一个只摘自己这批。
        includePhoneLink = [bool]$incPl
        phoneLinkExtra4  = @(if ($incPl) { Get-PhoneLinkExtra IPv4 } else { @() })
        phoneLinkExtra6  = @(if ($incPl) { Get-PhoneLinkExtra IPv6 } else { @() })
        # exit node 回来并成功写入 = 自动摘除那笔账结清了；forced 只在「-Force 顶着 exit node 关闭」时才是真
        pausedByExitNode = $false
        pausedAt   = $null
        forced     = [bool]$forcedThisRound
    }
    Write-JsonAtomic -Path $script:StateFile -Object $newState -Depth 6
}

function Invoke-PauseByExitNode {
    <# R3：exit node 关掉时，把「本工具自己写进去的」国内直连路由摘掉。
       那时候国内流量本来就已经直连，留着 4310/1830 条硬件路由只是污染表；
       exit node 回来之后 apply 会按同一份清单重写，不需要人工补。
       安全边界两条，缺一不可：
         ① 前缀 ∈（当前清单 ∪ state.json 记过的 extra4/extra6）
         ② (ifIndex, nextHop) == state.json 里当初写进去的那一套
       为什么不用「当前探测到的上行」：关 exit node 的人往往同时在换网络（家宽 ↔ 酒店），
       我们的路由还指着旧网关，按当前上行一条都匹配不到 —— 留下的正是 v1.0.2 修过的那类失效路由。
       Windows 路由没有名字字段（TailnetSplit-CN- 是 NRPT 规则前缀，不是路由标签），
       所以 (接口, 下一跳) 是唯一可行的归属判据。代价：同前缀 + 同物理网关的手工路由会被一并摘掉。 #>
    param([switch]$Quiet)

    $st = Get-SavedState
    if (-not $st -or (-not $st.uplink4 -and -not $st.uplink6)) {
        Write-Log '没有可用的写入记录（state.json 缺失或只剩开关），不知道当初写到哪，自动摘除跳过。' 'INFO'
        return
    }

    $incWx = Test-IncludeWechat
    $incPl = Test-IncludePhoneLink
    $set4 = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @(Get-CnPrefixes IPv4 -IncludeWechat:$incWx -IncludePhoneLink:$incPl)) { [void]$set4.Add($p) }
    # state.json 里两个来源的补充网段都要补进来：摘的时候认的是「当初写没写过」，
    # 不认「现在开关还开不开」。
    foreach ($p in @(if ($st.extra4) { @($st.extra4) } else { @() })) { [void]$set4.Add($p) }
    foreach ($p in @(if ($st.phoneLinkExtra4) { @($st.phoneLinkExtra4) } else { @() })) { [void]$set4.Add($p) }
    $set6 = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @(Get-CnPrefixes IPv6 -IncludeWechat:$incWx -IncludePhoneLink:$incPl)) { [void]$set6.Add($p) }
    foreach ($p in @(if ($st.extra6) { @($st.extra6) } else { @() })) { [void]$set6.Add($p) }
    foreach ($p in @(if ($st.phoneLinkExtra6) { @($st.phoneLinkExtra6) } else { @() })) { [void]$set6.Add($p) }

    $api  = Get-RouteApi
    $n4 = 0; $n6 = 0
    $cmds = [System.Collections.Generic.List[string]]::new()

    foreach ($fam in @('IPv4', 'IPv6')) {
        $up  = if ($fam -eq 'IPv4') { $st.uplink4 } else { $st.uplink6 }
        $set = if ($fam -eq 'IPv4') { $set4 } else { $set6 }
        if (-not $up -or $set.Count -eq 0) { continue }
        $ifIdx = [int]$up.IfIndex
        $hop   = Format-NextHop $up.NextHop

        if ($api) {
            $hit = [System.Collections.Generic.List[string]]::new()
            foreach ($row in $api::Dump($fam)) {
                $f = $row.Split('|')
                if ($f.Count -lt 4) { continue }
                if ([int]$f[1] -ne $ifIdx) { continue }
                if ((Format-NextHop $f[2]) -ne $hop) { continue }
                if (-not $set.Contains($f[0])) { continue }
                [void]$hit.Add($f[0])
            }
            if ($hit.Count -eq 0) { continue }
            if ($DryRun) {
                Write-Log ("[dry-run] exit node 关闭：将摘除 {0}（if {1} gw {2}）{3} 条" -f $fam, $ifIdx, $hop, $hit.Count)
                if ($fam -eq 'IPv4') { $n4 += $hit.Count } else { $n6 += $hit.Count }
                continue
            }
            $msg = ''
            $n = $api::DeleteMany($hit.ToArray(), $fam, $ifIdx, $hop, [ref]$msg)
            Write-Log ("  摘除 {0}（if {1} gw {2}）：{3}" -f $fam, $ifIdx, $hop, $msg)
            if ($fam -eq 'IPv4') { $n4 += $n } else { $n6 += $n }
        } else {
            $table = Get-RouteTable $fam
            $hit = @($set | Where-Object {
                $r = $table[$_]
                $r -and [int]$r.IfIndex -eq $ifIdx -and (Format-NextHop $r.NextHop) -eq $hop
            })
            if ($hit.Count -eq 0) { continue }
            if ($DryRun) {
                Write-Log ("[dry-run] exit node 关闭：将摘除 {0}（if {1} gw {2}）{3} 条（netsh 回退模式）" -f $fam, $ifIdx, $hop, $hit.Count)
                if ($fam -eq 'IPv4') { $n4 += $hit.Count } else { $n6 += $hit.Count }
                continue
            }
            $cmds.Add(('interface {0}' -f $fam.ToLowerInvariant()))
            foreach ($p in $hit) {
                $r = $table[$p]
                $cmds.Add(('delete route prefix={0} interface={1} nexthop={2} store=active' -f $p, $r.IfIndex, (Format-NextHop $r.NextHop)))
            }
            if ($fam -eq 'IPv4') { $n4 += $hit.Count } else { $n6 += $hit.Count }
        }
    }

    if ($DryRun) { return }
    if ($cmds.Count -gt 0) { Invoke-NetshRoutes -Commands $cmds.ToArray() }

    if ($n4 + $n6 -gt 0) {
        Write-Log ("exit node 已关闭：摘除本工具的国内路由 IPv4 {0} 条 / IPv6 {1} 条（exit node 重新启用后 apply 会自动重写）" -f $n4, $n6) `
            $(if ($Quiet) { 'INFO' } else { 'WARN' })
    } else {
        Write-Log 'exit node 已关闭：表里没有本工具写入的国内路由，无需摘除。' 'INFO'
    }

    # 已经是「exit node 关闭 + 已摘干净」的状态：不重复记账。
    # 否则每执行一次 apply 都会重写 state 并把 pausedAt 刷成当前时间，status 里「已于 X 摘除」的时间会一直漂移，
    # 「什么时候摘的」这个信息就废了。
    if ($st.pausedByExitNode -and ($n4 + $n6) -eq 0) { return }

    # 记账：pausedByExitNode 让 status / 下一次 apply 知道「这些路由是自动摘的，不是我消失了」。
    # uplink4/6 与 extra4/6 必须留着 —— exit node 回来重写时不用重新猜当初写到哪块网卡。
    # pausedAt 保留第一次摘除的时间：中间补删残余路由不该改写它。
    $pausedAt = if ($st.pausedByExitNode -and $st.pausedAt) { $st.pausedAt } else { (Get-Date).ToString('o') }
    $newState = [pscustomobject]@{
        includeWechat    = [bool]$incWx
        includePhoneLink = [bool]$incPl
        pausedByExitNode = $true
        pausedAt         = $pausedAt
        forced           = $false
        uplink4          = $st.uplink4
        uplink6          = $st.uplink6
        extra4           = @(if ($st.extra4) { @($st.extra4) } else { @() })
        extra6           = @(if ($st.extra6) { @($st.extra6) } else { @() })
        phoneLinkExtra4  = @(if ($st.phoneLinkExtra4) { @($st.phoneLinkExtra4) } else { @() })
        phoneLinkExtra6  = @(if ($st.phoneLinkExtra6) { @($st.phoneLinkExtra6) } else { @() })
        appliedAt        = $st.appliedAt
        total4           = 0
        total6           = 0
        verified4        = 0
        verified6        = 0
        mode             = 'paused-by-exit-node'
    }
    Write-JsonAtomic -Path $script:StateFile -Object $newState -Depth 6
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
    <# 摘路由同样要独占写权：和 watch 里的 apply 撞上时，一边删一边补是纯粹的内耗。 #>
    if ($DryRun) { Invoke-RemoveCore; return }
    $lk = Enter-StateLock -WaitSeconds 3
    if (-not $lk) {
        Write-Log '另一个进程正在写入（state\.lock 被占用），本次未改动任何路由。' 'ERROR'
        throw '另一个进程正在写入（state\.lock 被占用），稍后重试。'
    }
    try { Invoke-RemoveCore } finally { Exit-StateLock $lk }
}

function Invoke-RemoveCore {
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
    $api = Get-RouteApi
    # 当前口径（启用补充网段时含微信系与 Phone Link）+ state 里记录过的旧补充网段，两路并集才是「可能写进去的全部」
    $incWxRm = Test-IncludeWechat
    $incPlRm = Test-IncludePhoneLink
    $all4 = @(Get-CnPrefixes IPv4 -IncludeWechat:$incWxRm -IncludePhoneLink:$incPlRm)
    $all6 = @(Get-CnPrefixes IPv6 -IncludeWechat:$incWxRm -IncludePhoneLink:$incPlRm)
    # 补充清单是会刷新的快照：当初写进去的网段可能已不在当前清单里。
    # 按 state.json 的记录补回来一起删（两个来源各记一项），否则 off 之后这些路由会静默留在表里。
    if ($state) {
        foreach ($prop in @('extra4', 'phoneLinkExtra4')) {
            if ($state.$prop) { $all4 = @($all4 + @($state.$prop) | Select-Object -Unique) }
        }
        foreach ($prop in @('extra6', 'phoneLinkExtra6')) {
            if ($state.$prop) { $all6 = @($all6 + @($state.$prop) | Select-Object -Unique) }
        }
    }

    if ($api) {
        # 按「候选上行的 (接口, 下一跳)」逐个精确删：每次一次快照 + 一批删除，全量也就零点几秒
        foreach ($c in $cands4) {
            if ($DryRun) {
                $n4 += $api::CountMatching([string[]]$all4, 'IPv4', [int]$c.IfIndex, (Format-NextHop $c.NextHop))
                continue
            }
            $msg = ''
            $n4 += $api::DeleteMany([string[]]$all4, 'IPv4', [int]$c.IfIndex, (Format-NextHop $c.NextHop), [ref]$msg)
            Write-Log ("  IPv4（if {0} gw {1}）：{2}" -f $c.IfIndex, $c.NextHop, $msg)
        }
        foreach ($c in $cands6) {
            if ($DryRun) {
                $n6 += $api::CountMatching([string[]]$all6, 'IPv6', [int]$c.IfIndex, (Format-NextHop $c.NextHop))
                continue
            }
            $msg = ''
            $n6 += $api::DeleteMany([string[]]$all6, 'IPv6', [int]$c.IfIndex, (Format-NextHop $c.NextHop), [ref]$msg)
            Write-Log ("  IPv6（if {0} gw {1}）：{2}" -f $c.IfIndex, $c.NextHop, $msg)
        }
    } else {
        if ($cands4.Count -gt 0) {
            $table = Get-RouteTable IPv4
            # 用平行数组做匹配，别在方法参数里拼 -f 字符串（逗号会被当成方法实参分隔符）
            $idx = @($cands4 | ForEach-Object { [int]$_.IfIndex })
            $hop = @($cands4 | ForEach-Object { Format-NextHop $_.NextHop })
            $hit = @($all4 | Where-Object {
                $r = $table[$_]
                $r -and ($idx -contains [int]$r.IfIndex) -and ($hop -contains (Format-NextHop $r.NextHop))
            })
            if ($hit.Count -gt 0) {
                $cmds.Add('interface ipv4')
                foreach ($p in $hit) {
                    $r = $table[$p]
                    $cmds.Add(('delete route prefix={0} interface={1} nexthop={2} store=active' -f $p, $r.IfIndex, (Format-NextHop $r.NextHop)))
                }
                $n4 = $hit.Count
            }
        }
        if ($cands6.Count -gt 0) {
            $table = Get-RouteTable IPv6
            $idx = @($cands6 | ForEach-Object { [int]$_.IfIndex })
            $hop = @($cands6 | ForEach-Object { Format-NextHop $_.NextHop })
            $hit = @($all6 | Where-Object {
                $r = $table[$_]
                $r -and ($idx -contains [int]$r.IfIndex) -and ($hop -contains (Format-NextHop $r.NextHop))
            })
            if ($hit.Count -gt 0) {
                $cmds.Add('interface ipv6')
                foreach ($p in $hit) {
                    $r = $table[$p]
                    $cmds.Add(('delete route prefix={0} interface={1} nexthop={2} store=active' -f $p, $r.IfIndex, (Format-NextHop $r.NextHop)))
                }
                $n6 = $hit.Count
            }
        }
    }

    if ($DryRun) { Write-Log ("[dry-run] 将删除 IPv4 {0} 条 / IPv6 {1} 条" -f $n4, $n6); return }
    if (-not $api) {
        if ($n4 + $n6 -eq 0) { Write-Log '没有需要删除的路由。'; return }
        Invoke-NetshRoutes -Commands $cmds.ToArray()
        Write-Log ("已删除 IPv4 {0} 条 / IPv6 {1} 条" -f $n4, $n6)
    } elseif ($n4 + $n6 -eq 0) {
        Write-Log '没有需要删除的路由。'
    } else {
        Write-Log ("已删除 IPv4 {0} 条 / IPv6 {1} 条" -f $n4, $n6)
    }
    # 只清路由记录，保留「补充网段开关」这几项偏好：
    # off / remove 之后 uplink / appliedAt / extra 都必须消失（否则下次 apply 会拿旧上行去比对），
    # 但 -IncludeWechat / -IncludePhoneLink 是用户的配置选择，不是运行时状态，删了就得每次重新敲一遍。
    $keepWx = Test-IncludeWechat
    $keepPl = Test-IncludePhoneLink
    Write-JsonAtomic -Path $script:StateFile -Depth 4 `
        -Object ([pscustomobject]@{ includeWechat = [bool]$keepWx; includePhoneLink = [bool]$keepPl; clearedAt = (Get-Date).ToString('o') })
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
    # 诚实说明：off 只摘路由，不动 DNS。setup / dns-domestic 改过的 DNS 仍在生效，
    # 这时还说"已还原到原始状态"就是撒谎 —— 用户会以为全都回去了。
    if (Test-Path -LiteralPath $script:DnsBackupFile) {
        Write-Log '路由已摘除，但 DNS 分流仍在生效（setup / dns-domestic 改过）。要一并还原跑：tailnetsplit.ps1 dns-restore' 'WARN'
    } else {
        Write-Log '已还原到「全部流量走 exit node」的原始状态。恢复分流：tailnetsplit.ps1 on'
    }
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
    # R3 暂停态在下面好几处都要用到（暂停原因、微信补充、上次写入），一次读完别重复读盘
    $stAll = Get-SavedState
    $r3Paused = [bool]($stAll -and $stAll.pausedByExitNode)

    Write-Host ''
    Write-Host '== 分流开关 ==' -ForegroundColor Cyan
    # 判断「有没有装」以任务文件是否落盘为准，不能只信 Get-ScheduledTask：
    # SYSTEM 身份的任务，任务计划程序会赋予它一个只含 SYSTEM/Administrators 的
    # 安全描述符（TaskCache 里的 SD 值，与文件 ACL 是两套东西）。普通权限下
    # Get-ScheduledTask 查不到、schtasks /query 直接 Access denied，任务本身却在跑。
    $taskFile = Join-Path $env:WINDIR 'System32\Tasks\TailnetSplit'
    $taskOnDisk = Test-Path -LiteralPath $taskFile -ErrorAction SilentlyContinue
    $task = if ($taskOnDisk) { Get-ScheduledTask -TaskName 'TailnetSplit' -ErrorAction SilentlyContinue } else { $null }
    $pauseInfo = $null
    if (Test-Paused) { $pauseInfo = Get-Content -LiteralPath $script:PauseFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json }
    Write-Host ("  总开关         : {0}" -f $(if (Test-Paused) { 'off（已暂停，watch 空转、apply 会拒绝）' } else { 'on' })) `
        -ForegroundColor $(if (Test-Paused) { 'Yellow' } else { 'Green' })
    if ($pauseInfo) {
        $pauseAt = if ($pauseInfo.at -is [datetime]) { $pauseInfo.at.ToString('yyyy-MM-dd HH:mm:ss') } else { $pauseInfo.at }
        Write-Host ("  停用时间/原因  : {0} / {1}" -f $pauseAt, $pauseInfo.reason)
    }
    # R3：exit node 关闭导致的「自动摘除」是环境派生状态，不是用户意图（PAUSED 才是），
    # 所以只在没 PAUSED 时显示，并且写清楚恢复条件 —— 否则用户只会看到「国内路由 0/4310」以为工具坏了。
    if (-not (Test-Paused)) {
        $stInfo = $stAll
        if ($stInfo -and $stInfo.forced) {
            Write-Host '  暂停原因       : exit node 未启用，但路由是 -Force 显式铺的（保持不动）' -ForegroundColor Yellow
        } elseif ($stInfo -and $stInfo.pausedByExitNode) {
            $pAt = if ($stInfo.pausedAt) { ([datetime]$stInfo.pausedAt).ToString('yyyy-MM-dd HH:mm:ss') } else { '未知时间' }
            Write-Host ("  暂停原因       : exit node 未启用，{0} 已自动摘除国内路由（重新启用 exit node 后自动恢复）" -f $pAt) -ForegroundColor Yellow
        }
    }
    $taskDesc = if ($task) { "已注册（$($task.State)）" }
                elseif ($taskOnDisk) { '已注册（SYSTEM 任务，普通权限看不到详情）' }
                else { '未注册' }
    Write-Host ("  开机守护任务   : {0}" -f $taskDesc)
    # 「任务已注册」只说明有东西会被拉起，不说明它还在转：卡死、被结束、空转都看不出来。
    # 心跳由 watch 自己每轮写，比查进程更准（进程可能在，但循环已经卡死在一次 apply 里）。
    $hbTxt = ''; $hbColor = 'DarkGray'; $hbTip = ''
    if (-not (Test-Path -LiteralPath $script:HeartbeatFile)) {
        $hbTxt = '无心跳（旧版本，或还没跑过 watch；重跑 task-install 换成新版）'
    } else {
        try {
            $hb = Get-Content -LiteralPath $script:HeartbeatFile -Raw -ErrorAction Stop | ConvertFrom-Json
            $iv = if ($hb.intervalSeconds) { [int]$hb.intervalSeconds } else { 30 }
            $ageSec = ((Get-Date) - [datetime]$hb.at).TotalSeconds
            $ageTxt = if ($ageSec -lt 120) { '{0:N0}s 前' -f $ageSec } else { '{0:N1} 分钟前' -f ($ageSec / 60) }
            $aliveProc = Get-Process -Id ([int]$hb.pid) -ErrorAction SilentlyContinue
            $aliveTxt = if ($aliveProc) { '' } else { '，进程已不在' }
            if ($ageSec -gt (10 * $iv)) {
                $hbTxt = '⚠ 心跳停滞（最近一次 {0}{1}，间隔 {2}s）' -f $ageTxt, $aliveTxt, $iv
                $hbColor = 'Red'
                $hbTip = '结束该进程后 Start-ScheduledTask -TaskName TailnetSplit'
            } elseif ($ageSec -gt (3 * $iv)) {
                $hbTxt = '⚠ 心跳停滞（最近一次 {0}，间隔 {1}s）' -f $ageTxt, $iv
                $hbColor = 'Yellow'
                $hbTip = '先观察一轮；超过 {0}s 还没更新再重启任务' -f (10 * $iv)
            } else {
                $hbTxt = '{0}（PID {1}{2}，间隔 {3}s，第 {4} 轮）' -f $ageTxt, $hb.pid, $aliveTxt, $iv, $hb.rounds
                $hbColor = if ($aliveProc) { 'Green' } else { 'Yellow' }
            }
        } catch {
            $hbTxt = '心跳文件读不出来（可能正被重写），watch 下一轮会覆盖'
            $hbColor = 'Yellow'
        }
    }
    Write-Host ("  watch 心跳     : {0}" -f $hbTxt) -ForegroundColor $hbColor
    if ($hbTip) { Write-Host ("                   建议：{0}" -f $hbTip) -ForegroundColor Yellow }
    Write-Host '  一键还原       : tailnetsplit.ps1 off（摘路由）| panic（停服务，瞬时）' -ForegroundColor DarkGray

    Write-Host '== Tailscale ==' -ForegroundColor Cyan
    Write-Host ("  backend        : {0}" -f $(if ($ts.Running) { 'Running' } else { '未运行/未登录' }))
    Write-Host ("  exit node      : {0}" -f $(if ($ts.ExitNodeOn) { "$($ts.ExitNodeName) ($($ts.ExitNodeId))" } else { '未启用' }))
    $cnRuleCount = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like ($script:CnRulePrefix + '*') }).Count
    $dnsDesc = if (-not $ts.DnsOn) {
        '未接管'
    } elseif ($cnRuleCount -gt 0) {
        "接管中；国内域名已分域（{0} 条 NRPT）" -f $cnRuleCount
    } else {
        '接管中（国内域名解析到海外边缘，未分域 —— 默认取舍）'
    }
    Write-Host ("  tailscale DNS  : {0}" -f $dnsDesc)

    Write-Host '== 上行链路 ==' -ForegroundColor Cyan
    if ($v4) {
        # 单一上行时不会去查 InterfaceMetric（省 4 秒），所以这里 metric 可能拿不到，显示成 auto
        $mf = if ($v4.Total -gt 0) { " metric=$($v4.Total)" } else { ' metric=auto' }
        Write-Host ("  IPv4           : {0} (if {1}) gw={2}{3}" -f $v4.Alias, $v4.IfIndex, $v4.NextHop, $mf)
        $fb = Get-UplinkNote $v4
        if ($fb) { Write-Host ("     ↳ {0}" -f $fb) -ForegroundColor Yellow }
    }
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
        # 暂停态下 0/4288 是设计结果，行尾点一下，免得跟「写失败」混为一谈
        $pzTip = if ($r3Paused) { '（已按 exit node 关闭暂停摘除，属预期）' } else { '' }
        Write-Host ("  IPv4           : {0}/{1} 条已指向 {2}{3}" -f $ok, $cn.Count, $v4.Alias, $pzTip)
        # 有这条但下一跳不是当前网关：多半换了网络（网关变了）。这种状态下 apply 若不先摘，
        # CreateIpForwardEntry2 会一直回「已存在」，看着是 0/4310 却怎么跑都补不上。
        $wrong4 = @($cn | Where-Object {
            $r = $table[$_]
            $r -and -not ([int]$r.ifIndex -eq $v4.IfIndex -and (Format-NextHop $r.NextHop) -eq (Format-NextHop $v4.NextHop))
        })
        if ($wrong4.Count -gt 0) {
            $hops = ($wrong4 | ForEach-Object { "if {0} gw {1}" -f $table[$_].ifIndex, (Format-NextHop $table[$_].NextHop) } |
                Sort-Object -Unique) -join '、'
            Write-Host ("                   其中 {0} 条存在但下一跳过期（{1}）；换过网络时，执行一次 apply 会先摘除旧路由再写入" -f $wrong4.Count, $hops) -ForegroundColor Yellow
        }
    }
    if ($v6) {
        $table6 = Get-RouteTable IPv6
        $cn6 = @(Get-CnPrefixes IPv6)
        $ok6 = @($cn6 | Where-Object { $table6[$_] -and [int]$table6[$_].ifIndex -eq $v6.IfIndex -and (Format-NextHop $table6[$_].NextHop) -eq (Format-NextHop $v6.NextHop) }).Count
        $pzTip6 = if ($r3Paused) { '（已按 exit node 关闭暂停摘除，属预期）' } else { '' }
        Write-Host ("  IPv6           : {0}/{1} 条已指向 {2}{3}" -f $ok6, $cn6.Count, $v6.Alias, $pzTip6)
    }
    # 补充网段各占一行、单独计数：默认不启用。混进上面的 CN 数字里，用户就分不清
    # 「4288 条客观段」和「X 条某 App 的快照」各自占多少。
    # 微信系与 Phone Link 共用同一段渲染逻辑（一次整表快照 + 同一套措辞/配色），
    # 免得两个来源各写一套，慢慢漂成两种口径。
    $incWx = Test-IncludeWechat
    $incPl = Test-IncludePhoneLink
    $wx4 = @(Get-WechatExtra IPv4)
    $wx6 = @(Get-WechatExtra IPv6)
    $pl4 = @(Get-PhoneLinkExtra IPv4)
    $pl6 = @(Get-PhoneLinkExtra IPv6)
    $tbl4 = if ($v4) { Get-RouteTable IPv4 } else { @{} }
    $tbl6 = if ($v6) { Get-RouteTable IPv6 } else { @{} }
    $showExtra = {
        param([string]$Label, [bool]$On, [array]$Ex4, [array]$Ex6, [string]$Flag)
        # 用 Format-Cell 按显示宽度补到 15 列，与上面「总开关 / 上次写入」几行的冒号对齐；
        # 「Phone Link 补充网段」比 15 列宽，它那一行会多出 4 列（宁可歪一点也不截断标签）。
        $lbl = Format-Cell $Label 15
        if (-not $On) {
            Write-Host ("  {0}: 未启用（清单就绪：v4 {1} / v6 {2} 条；setup {3} 才并入）" -f `
                $lbl, $Ex4.Count, $Ex6.Count, $Flag) -ForegroundColor DarkGray
            return
        }
        $ok4 = 0; $ok6 = 0
        if ($v4 -and $Ex4.Count -gt 0) {
            $ok4 = @($Ex4 | Where-Object {
                $tbl4[$_] -and [int]$tbl4[$_].IfIndex -eq $v4.IfIndex -and
                (Format-NextHop $tbl4[$_].NextHop) -eq (Format-NextHop $v4.NextHop) }).Count
        }
        if ($v6 -and $Ex6.Count -gt 0) {
            $ok6 = @($Ex6 | Where-Object {
                $tbl6[$_] -and [int]$tbl6[$_].IfIndex -eq $v6.IfIndex -and
                (Format-NextHop $tbl6[$_].NextHop) -eq (Format-NextHop $v6.NextHop) }).Count
        }
        if ($r3Paused) {
            # 暂停态下这里必然 0/N —— 原来的「已启用（0/22 已生效）」读起来像自相矛盾的坏消息
            Write-Host ("  {0}: 已随暂停摘除（v4 0/{1}、v6 0/{2}），重开 exit node 后自动写回" -f `
                $lbl, $Ex4.Count, $Ex6.Count) -ForegroundColor DarkGray
        } else {
            $allOk = (($ok4 + $ok6) -eq ($Ex4.Count + $Ex6.Count))
            Write-Host ("  {0}: 已启用（v4 {1}/{2}、v6 {3}/{4} 条已生效）" -f `
                $lbl, $ok4, $Ex4.Count, $ok6, $Ex6.Count) -ForegroundColor $(if ($allOk) { 'Green' } else { 'Yellow' })
        }
    }
    & $showExtra '微信补充网段' $incWx $wx4 $wx6 '-IncludeWechat'
    & $showExtra 'Phone Link 补充网段' $incPl $pl4 $pl6 '-IncludePhoneLink'
    if (Test-Path -LiteralPath $script:StateFile) {
        $s = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json
        # off/remove 之后 state 里只剩开关记录（没有 appliedAt），这时不该打一行空的「上次写入」
        if ($s.appliedAt) {
            $atTxt = $s.appliedAt
            if ($r3Paused -and $s.pausedAt) {
                # 暂停后不再写入，appliedAt 是暂停前那次的记录
                $atTxt = '{0}（{1} exit node 关闭后暂停，此为暂停前最后一次写入）' -f $s.appliedAt, ([datetime]$s.pausedAt).ToString('yyyy-MM-dd HH:mm:ss')
            }
            Write-Host ("  上次写入       : {0}" -f $atTxt)
        }
    }
    $meta = Join-Path $DataDir 'meta.json'
    if (Test-Path -LiteralPath $meta) {
        $m = Get-Content -LiteralPath $meta -Raw | ConvertFrom-Json
        Write-Host ("  清单生成时间   : {0}" -f $m.generatedAt)
    }

    Write-Host '== 最近告警 ==' -ForegroundColor Cyan
    if (Test-Path -LiteralPath $script:LogFile) {
        # -Tail 500：watch 常驻后日志会很长，扫尾部足够（正常运行时告警很稀少）
        $bad = @(Get-Content -LiteralPath $script:LogFile -Tail 500 -Encoding utf8 -ErrorAction SilentlyContinue |
                 Where-Object { $_ -match '\[WARN\]|\[ERROR\]' } | Select-Object -Last 3)
        if ($bad.Count) {
            foreach ($b in $bad) { Write-Host ("  {0}" -f $b) -ForegroundColor Yellow }
        } else {
            Write-Host '  无（最近 500 行里没有 WARN/ERROR）' -ForegroundColor Green
        }
    } else {
        Write-Host '  还没有日志文件' -ForegroundColor DarkGray
    }
    Write-Host ("  看日志         : tailnetsplit.ps1 log -Lines 100") -ForegroundColor DarkGray
    Write-Host ("  日志文件       : {0}" -f $script:LogFile) -ForegroundColor DarkGray
    Write-Host ("  结构化状态     : {0}" -f $script:StateFile) -ForegroundColor DarkGray
    Write-Host ''
}

function Select-CoverageTarget {
    <# 覆盖对账的抽样：族间按清单条数分配名额，族内按掩码长度排序后等距取。
       排序后等距 = 每个掩码长度都按比例被摸到，且同一参数下每次抽样结果一致（复跑能对比同一批）。
       微信补充段不参与抽样而是全量核对、单独计数：它只有二十几条，混进主比分母反而看不清主段覆盖率。 #>
    param([int]$N = 200, [switch]$Full)

    $main4 = @(Get-CnPrefixes IPv4)
    $main6 = @(Get-CnPrefixes IPv6)

    $pick = {
        param([string[]]$List, [int]$Quota)
        if ($List.Count -eq 0 -or $Quota -le 0) { return @() }
        if ($Quota -ge $List.Count) { return @($List) }
        $sorted = @($List | Sort-Object { [int](([string]$_).Split('/')[1]) })
        $step = $sorted.Count / $Quota
        @(for ($i = 0; $i -lt $Quota; $i++) { $sorted[[int][Math]::Floor($i * $step)] })
    }

    if ($Full) {
        $q4 = $main4.Count; $q6 = $main6.Count
    } else {
        $tot = $main4.Count + $main6.Count
        $q4 = if ($tot -gt 0) { [int][Math]::Round($N * $main4.Count / $tot) } else { 0 }
        $q6 = [Math]::Max(0, $N - $q4)
    }

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($p in (& $pick $main4 $q4)) {
        $out.Add([pscustomobject]@{ Family = 'IPv4'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $false; Source = 'CN' })
    }
    foreach ($p in (& $pick $main6 $q6)) {
        $out.Add([pscustomobject]@{ Family = 'IPv6'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $false; Source = 'CN' })
    }
    # 补充段按来源分开标注：核对结果要能说清「被抢走的那条是谁的」，
    # 两个来源混成一个 Extra 标记时，反例只写「补充段」，读者还得自己去比对。
    if (Test-IncludeWechat) {
        foreach ($p in @(Get-WechatExtra IPv4)) {
            $out.Add([pscustomobject]@{ Family = 'IPv4'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $true; Source = '微信' })
        }
        foreach ($p in @(Get-WechatExtra IPv6)) {
            $out.Add([pscustomobject]@{ Family = 'IPv6'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $true; Source = '微信' })
        }
    }
    if (Test-IncludePhoneLink) {
        foreach ($p in @(Get-PhoneLinkExtra IPv4)) {
            $out.Add([pscustomobject]@{ Family = 'IPv4'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $true; Source = 'Phone Link' })
        }
        foreach ($p in @(Get-PhoneLinkExtra IPv6)) {
            $out.Add([pscustomobject]@{ Family = 'IPv6'; Prefix = $p; Dest = (Get-SampleAddress $p); Extra = $true; Source = 'Phone Link' })
        }
    }
    # 直接输出数组（不要用 ,$arr 包成一层）：调用方一律 @(...) 接，包一层会让 Where-Object 过滤不到元素
    $out.ToArray()
}

function Invoke-Verify {
    $v4 = Get-Uplink IPv4
    if (-not $v4) { throw '找不到上行网卡' }

    $tsNow = Get-TailscaleState
    # R3 之后，verify 必须知道「现在是不是按 exit node 关闭自动暂停了」：
    # 暂停态下国内路由本来就不该在表里，再用「条数够不够 / 内核选谁」去判，只会得出反向结论。
    $stV = Get-SavedState
    $r3Paused = [bool]($stV -and $stV.pausedByExitNode)
    $exitOn = [bool]$tsNow.ExitNodeOn
    $names = @{}
    # Get-NetAdapter 本机实测 5.2 秒，直接查 CIM 类只要百来毫秒
    foreach ($a in (Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName MSFT_NetAdapter -ErrorAction SilentlyContinue)) {
        $names[[int]$a.InterfaceIndex] = $a.Name
    }
    $api = Get-RouteApi

    # 键=探针地址，值=@(方向, 说明)
    $targets = [ordered]@{
        '223.5.5.5'       = @('国内', '阿里 DNS')
        '114.114.114.114' = @('国内', '114 DNS')
        '119.29.29.29'    = @('国内', 'DNSPod')
        '180.101.50.242'  = @('国内', '百度')
        '1.1.1.1'         = @('海外', 'Cloudflare')
        '8.8.8.8'         = @('海外', 'Google DNS')
    }
    # 出口节点的 100.x 地址从 tailscale status 里取，不写死
    if ($tsNow.ExitNodeIp) { $targets[$tsNow.ExitNodeIp] = @('tailnet', 'exit node') }

    # ---- 1. 路由命中 ----
    Write-Host ''
    Write-Host '== 1. 路由命中（内核视角：这个目的地会从哪块网卡出去）==' -ForegroundColor Cyan
    Write-Host ("  {0}{1}{2}{3}" -f (Format-Cell '目的地' 18), (Format-Cell '方向' 8), (Format-Cell '命中接口' 24), '下一跳') -ForegroundColor DarkGray
    foreach ($ip in $targets.Keys) {
        $dir = $targets[$ip][0]
        $ifIdx = -1
        $hop = ''
        if ($api) {
            # 进程内问内核，实测 <1ms/次；Find-NetRoute 在大表下要 540ms
            $br = $api::BestRouteFor($ip)
            if ($br) { $f = $br.Split('|'); $ifIdx = [int]$f[0]; $hop = $f[1] }
        } else {
            $r = Find-NetRoute -RemoteIPAddress $ip -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($r) { $ifIdx = [int]$r.InterfaceIndex; $hop = Format-NextHop $r.NextHop }
        }
        if ($ifIdx -lt 0) {
            Write-Host ("  {0}{1}无路由" -f (Format-Cell $ip 18), (Format-Cell $dir 8)) -ForegroundColor Red
            continue
        }
        $alias = $names[$ifIdx]
        if (-not $alias) { $alias = 'if {0}' -f $ifIdx }
        $isTs = [bool]($alias -match 'Tailscale')
        $hopTxt = if ($hop -eq '0.0.0.0' -or $hop -eq '::') { '直连（同 tailnet）' } else { $hop }

        if ($dir -eq '国内') {
            $color = if ($isTs) { 'Red' } else { 'Green' }
            $tag = if ($isTs) { '   <-- 不对：国内应该走物理网卡' } else { '' }
        } elseif ($dir -eq '海外') {
            if ($isTs) {
                $color = 'Green'; $tag = ''
            } elseif (-not $exitOn) {
                # exit node 关着，海外本来就该走物理链路 —— 这不是异常，别拿黄字吓人
                $color = 'DarkGray'; $tag = '   （exit node 未启用，海外走物理属预期）'
            } else {
                $color = 'Yellow'; $tag = '   <-- 海外也走物理链路？'
            }
        } else {
            $color = 'Yellow'; $tag = ''
        }
        Write-Host ("  {0}{1}{2}{3}{4}" -f (Format-Cell $ip 18), (Format-Cell $dir 8),
            (Format-Cell ("{0} (if {1})" -f $alias, $ifIdx) 24), $hopTxt, $tag) -ForegroundColor $color
    }

    # ---- 2. 实测出口 ----
    Write-Host ''
    Write-Host '== 2. 实测出口（真发 HTTP 请求，看公网看到的是谁；仅 IPv4）==' -ForegroundColor Cyan
    $dom = $null
    $overseas = $null
    if ($NoProbe) {
        Write-Host '  已跳过（-NoProbe）' -ForegroundColor DarkGray
    } else {
        $dom = Get-PublicEgress -Kind Domestic
        $overseas = Get-PublicEgress -Kind Foreign
        Write-Host ("  {0,-8} {1,-24} {2,-17} {3}" -f '方向', '查询端点', '出口公网 IP', '耗时') -ForegroundColor DarkGray
        foreach ($p in @($dom, $overseas)) {
            $label = if ($p.Kind -eq 'Domestic') { '国内' } else { '海外' }
            $ipTxt = if ($p.Ok) { $p.Ip } else { '—' }
            $msTxt = if ($p.Ok) { "{0} ms" -f $p.Ms } else { '' }
            Write-Host ("  {0,-8} {1,-24} {2,-17} {3}" -f $label, $p.Via, $ipTxt, $msTxt) `
                -ForegroundColor $(if ($p.Ok) { 'Green' } else { 'Red' })
            if (-not $p.Ok) { Write-Host ("      原因：{0}" -f $p.Error) -ForegroundColor Red }
        }
    }

    # ---- 3. 物理链路自检（不经 DNS，纯 IP 直连）----
    $bypass = Test-EgressBypass -Uplink $v4
    Write-Host ''
    Write-Host '== 3. 物理链路自检（IP 直连，不经 DNS）==' -ForegroundColor Cyan
    Write-Host ("  {0}  {1}（源地址 {2}，目标 223.5.5.5 / 1.1.1.1:443）" -f $bypass.State, $bypass.Detail, $bypass.Source) `
        -ForegroundColor $(if ($bypass.State -eq 'ok') { 'Green' } else { 'Red' })
    if ($bypass.State -eq 'blocked') {
        Write-Host '  killswitch 按出站网卡拦截，与目的地无关。要真走物理链路：打补丁，或先 -Action unlock。' -ForegroundColor Yellow
    } elseif ($bypass.State -eq 'timeout') {
        Write-Host '  两个探针都超时 —— 通常是本机没网或网关不通，与 killswitch 无关。' -ForegroundColor Yellow
    }


    # ---- 4. 补充网段专项断言（微信 / Phone Link，各自按开关执行）----
    # 默认关闭：工具默认只管国家级 CN 段，两份补充清单都是可选扩展。
    # 未启用时既不报红字也不下结论 —— 否则「有对端走 Tailscale」会让人以为工具坏了，
    # 实际是这一块根本没启用，报出来的红字纯属噪音。
    # 判据分两层，主判据是「进程真实建立的连接」，不是 DNS 解析结果：
    # 微信自带 HTTPDNS / 会缓存 IP，系统 DNS 给出什么，并不等于它实际连什么。
    # 这一节要是拿 DNS 答案下结论，就可能「断言全绿但消息照样绕国外」。
    Write-Host ''
    $incWxV = Test-IncludeWechat
    $incPlV = Test-IncludePhoneLink
    Write-Host '== 4. 补充网段专项断言（微信 / Phone Link，按开关执行）==' `
        -ForegroundColor $(if ($incWxV -or $incPlV) { 'Cyan' } else { 'DarkGray' })
    if (-not $incWxV -and -not $incPlV) {
        Write-Host '  未启用（两者默认关闭）。工具默认只做国家级 CN 段分流；' -ForegroundColor DarkGray
        Write-Host '  微信系与 Phone Link 补充网段都是可选扩展：setup -IncludeWechat / setup -IncludePhoneLink 才并入。' -ForegroundColor DarkGray
        Write-Host '  说明见 README「可选扩展：补充网段（微信系 / Phone Link）」。' -ForegroundColor DarkGray
    } elseif (-not $incWxV) {
        Write-Host ("  微信专项   未启用（清单就绪：v4 {0} / v6 {1} 条；setup -IncludeWechat 才并入）" -f `
            @(Get-WechatExtra IPv4).Count, @(Get-WechatExtra IPv6).Count) -ForegroundColor DarkGray
    } else {

    $ex4 = @(Get-WechatExtra IPv4)
    $ex6 = @(Get-WechatExtra IPv6)
    $exEmpty = ($ex4.Count -eq 0 -and $ex6.Count -eq 0)
    Write-Host ("  微信清单   IPv4 {0} 条 / IPv6 {1} 条" -f $ex4.Count, $ex6.Count) -ForegroundColor $(if ($exEmpty) { 'Yellow' } else { 'DarkGray' })
    if ($exEmpty) {
        Write-Host '             空清单 = 微信系没有任何网段被单独拉直。跑 tools\update-wechat-extra.ps1 生成，再 apply 写入。' -ForegroundColor Yellow
    }

    # 4.1 实际连接（地面真值）
    $wxProc = @(Get-Process -Name 'Weixin', 'WeChat', 'WeChatAppEx', 'WeChatApp' -ErrorAction SilentlyContinue)
    if ($wxProc.Count -eq 0) {
        Write-Host '  实际连接   微信未运行，跳过（启动并登录微信后再跑 verify 才有意义）' -ForegroundColor DarkGray
    } else {
        $wxPid = @{}
        foreach ($p in $wxProc) { $wxPid[[int]$p.Id] = $p.ProcessName }
        # IPv4 / IPv6 一起看：只查 IPv4 会漏掉走隧道的 IPv6 长连接（实测微信有两条）
        $wxConn = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
            Where-Object { $wxPid.ContainsKey([int]$_.OwningProcess) -and $_.RemoteAddress -notmatch '^(127\.|::1$|0\.0\.0\.0|::$)' })
        $uniq = @{}
        foreach ($c in $wxConn) { $uniq[$c.RemoteAddress] = [int]$c.OwningProcess }
        if ($uniq.Count -eq 0) {
            Write-Host ("  实际连接   微信在跑（{0} 个进程）但当前没有已建立的连接，无法判定" -f $wxProc.Count) -ForegroundColor Yellow
        } else {
            $onPhy = 0
            $offPhy = @()
            foreach ($addr in ($uniq.Keys | Sort-Object)) {
                $ifIdx = -1
                if ($api) {
                    $br = $api::BestRouteFor($addr)
                    if ($br) { $ifIdx = [int]($br.Split('|')[0]) }
                } else {
                    $r = Find-NetRoute -RemoteIPAddress $addr -ErrorAction SilentlyContinue | Select-Object -First 1
                    if ($r) { $ifIdx = [int]$r.InterfaceIndex }
                }
                $alias = if ($names[$ifIdx]) { $names[$ifIdx] } else { 'if {0}' -f $ifIdx }
                $isTs = [bool]($alias -match 'Tailscale')
                if ($isTs) { $offPhy += ('{0} -> {1}（{2}）' -f $wxPid[$uniq[$addr]], $addr, $alias) } else { $onPhy++ }
            }
            Write-Host ("  实际连接   {0} 个进程 / {1} 条连接（去重 {2} 个对端）：走物理 {3}，走 Tailscale {4}" -f `
                $wxProc.Count, $wxConn.Count, $uniq.Count, $onPhy, $offPhy.Count) `
                -ForegroundColor $(if ($offPhy.Count -eq 0) { 'Green' } elseif ($onPhy -eq 0) { 'Red' } else { 'Yellow' })
            if ($offPhy.Count -gt 0) {
                foreach ($f in $offPhy) { Write-Host ("    {0}" -f $f) -ForegroundColor Red }
                Write-Host '    ↑ 这些对端没走国内。微信会按自己的 HTTPDNS / 缓存 IP 选路，清单里没有就重跑生成器再 apply。' -ForegroundColor Yellow
                Write-Host '      若刷新清单后仍不消，说明微信连的是清单外的地址 —— 抓取期间关 exit node 是唯一确定的做法。' -ForegroundColor Yellow
            }
        }
    }

    # 4.2 DNS 覆盖（辅助：只说明「解析出来的地址有没有被拉直」，不单独下结论）
    if (Test-Path -LiteralPath $script:WechatDomainFile) {
        $wxDomains = @(Get-Content -LiteralPath $script:WechatDomainFile |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' })
        $resolved = @{}
        foreach ($d in $wxDomains) {
            foreach ($t in @('A', 'AAAA')) {
                foreach ($rec in @(Resolve-DnsName -Name $d -Type $t -DnsOnly -ErrorAction SilentlyContinue)) {
                    if ($rec.IPAddress -match '^\d+\.\d+\.\d+\.\d+$' -or $rec.IPAddress -match ':') { $resolved[$rec.IPAddress] = $d }
                }
            }
        }
        $dnsPhy = 0
        $dnsOff = @()
        foreach ($ip in $resolved.Keys) {
            $ifIdx = -1
            if ($api) {
                $br = $api::BestRouteFor($ip)
                if ($br) { $ifIdx = [int]($br.Split('|')[0]) }
            } else {
                $r = Find-NetRoute -RemoteIPAddress $ip -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($r) { $ifIdx = [int]$r.InterfaceIndex }
            }
            if ($ifIdx -ge 0 -and -not ($names[$ifIdx] -match 'Tailscale')) { $dnsPhy++ } else { $dnsOff += ('{0}（{1}）' -f $ip, $resolved[$ip]) }
        }
        Write-Host ("  解析覆盖   {0} 个域名 → {1} 个地址：走物理 {2}，走 Tailscale {3}" -f `
            $wxDomains.Count, $resolved.Count, $dnsPhy, $dnsOff.Count) `
            -ForegroundColor $(if ($dnsOff.Count -eq 0) { 'Green' } else { 'DarkYellow' })
        if ($dnsOff.Count -gt 0 -and $dnsOff.Count -le 10) {
            foreach ($x in ($dnsOff | Sort-Object)) { Write-Host ("    {0}" -f $x) -ForegroundColor DarkYellow }
        }
    }
    if ($r3Paused) {
        Write-Host '  ↳ 已按「exit node 关闭自动摘路由」暂停：以上「走物理」为预期结果，不代表补充清单未生效。' -ForegroundColor DarkGray
    }

    }

    # 4.3 Phone Link 实际连接（同上：只在启用 -IncludePhoneLink 时跑，未启用只打灰字）
    # 为什么要单独看它：Phone Link 的 CrossDeviceService 并不连手机所在局域网，
    # 它连的是微软云端（Azure 的 20.x / 13.x 段）。exit node 开着时这些连接会整条走隧道，
    # 于是即使手机与电脑在同一 Wi-Fi 下，手机连接仍显示 Disconnected。
    if ($incPlV) {
        $plv4 = @(Get-PhoneLinkExtra IPv4)
        $plv6 = @(Get-PhoneLinkExtra IPv6)
        $plvEmpty = ($plv4.Count -eq 0 -and $plv6.Count -eq 0)
        Write-Host ("  Phone Link 清单 IPv4 {0} 条 / IPv6 {1} 条" -f $plv4.Count, $plv6.Count) `
            -ForegroundColor $(if ($plvEmpty) { 'Yellow' } else { 'DarkGray' })
        if ($plvEmpty) {
            Write-Host '             空清单 = 没有任何微软云端网段被单独拉直。跑 tools\update-phonelink-extra.ps1 生成，再 apply 写入。' -ForegroundColor Yellow
        }
        $plProc = @(Get-Process -Name 'PhoneExperienceHost', 'CrossDeviceService', 'YourPhoneAppProxyHost' -ErrorAction SilentlyContinue)
        if ($plProc.Count -eq 0) {
            Write-Host '  实际连接   Phone Link 未运行，跳过（打开「手机连接」并连上手机后再跑 verify 才有意义）' -ForegroundColor DarkGray
        } else {
            $plPid = @{}
            foreach ($p in $plProc) { $plPid[[int]$p.Id] = $p.ProcessName }
            # 与微信那段同口径：IPv4 / IPv6 一起看，排除回环与未分配地址
            $plConn = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
                Where-Object { $plPid.ContainsKey([int]$_.OwningProcess) -and $_.RemoteAddress -notmatch '^(127\.|::1$|0\.0\.0\.0|::$)' })
            $plUniq = @{}
            foreach ($c in $plConn) {
                # 记下本端地址：路由已经改对、但连接是改之前建立的，Socket 仍绑在隧道地址上。
                # 只看路由会把它判成「已走物理」，恰恰把「现在为什么还 Disconnected」藏起来。
                $plUniq[$c.RemoteAddress] = [pscustomobject]@{ Pid = [int]$c.OwningProcess; Local = $c.LocalAddress }
            }
            if ($plUniq.Count -eq 0) {
                Write-Host ("  实际连接   Phone Link 在跑（{0} 个进程）但当前没有已建立的连接，无法判定" -f $plProc.Count) -ForegroundColor Yellow
            } else {
                $plOnPhy = 0
                $plOffPhy = @()
                $plStale = @()
                foreach ($addr in ($plUniq.Keys | Sort-Object)) {
                    $u = $plUniq[$addr]
                    $ifIdx = -1
                    if ($api) {
                        $br = $api::BestRouteFor($addr)
                        if ($br) { $ifIdx = [int]($br.Split('|')[0]) }
                    } else {
                        $r = Find-NetRoute -RemoteIPAddress $addr -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($r) { $ifIdx = [int]$r.InterfaceIndex }
                    }
                    $alias = if ($names[$ifIdx]) { $names[$ifIdx] } else { 'if {0}' -f $ifIdx }
                    $localTs = $u.Local -match '^100\.(6[4-9]|7\d|8\d|9\d|1[01]\d|12[0-7])\.'
                    if ($alias -match 'Tailscale') {
                        # 路由本身还指向隧道：重连也不会换路，属于清单/路由没覆盖到
                        $plOffPhy += ('{0} -> {1}（路由 {2}）' -f $plPid[$u.Pid], $addr, $alias)
                    } elseif ($localTs) {
                        # 路由已改对，但这条连接的本端还是 100.64 的隧道地址：等它重连
                        $plStale += ('{0} -> {1}（本端 {2}）' -f $plPid[$u.Pid], $addr, $u.Local)
                    } else { $plOnPhy++ }
                }
                Write-Host ("  实际连接   {0} 个进程 / {1} 条连接（去重 {2} 个对端）：走物理 {3}，仍经隧道 {4}，分流前建立的旧连接 {5}" -f `
                    $plProc.Count, $plConn.Count, $plUniq.Count, $plOnPhy, $plOffPhy.Count, $plStale.Count) `
                    -ForegroundColor $(if ($plOffPhy.Count -gt 0) { 'Red' } elseif ($plStale.Count -gt 0 -or $plOnPhy -eq 0) { 'Yellow' } else { 'Green' })
                if ($plOffPhy.Count -gt 0) {
                    foreach ($f in $plOffPhy) { Write-Host ("    {0}" -f $f) -ForegroundColor Red }
                    Write-Host '    ↑ 这些对端的路由仍指向 Tailscale。Phone Link 连的是微软云端，补充清单里没有就重跑 tools\update-phonelink-extra.ps1 再 apply。' -ForegroundColor Yellow
                    Write-Host '      清单只覆盖实际连过的 /24，微软换段后会漏；新段属微软 / Azure 公共段，先确认再补，不要并进主 CN 清单。' -ForegroundColor Yellow
                }
                if ($plStale.Count -gt 0) {
                    foreach ($f in $plStale) { Write-Host ("    {0}" -f $f) -ForegroundColor DarkYellow }
                    Write-Host '    ↳ 路由已改对，但这些连接是在分流生效前建立的，本端还绑在隧道地址上；重连（或重启手机连接）后才走物理网卡。' -ForegroundColor DarkYellow
                }
            }
        }
        if ($r3Paused) {
            Write-Host '  ↳ 已按「exit node 关闭自动摘路由」暂停：以上「走物理」为预期结果，不代表补充清单未生效。' -ForegroundColor DarkGray
        }
    } elseif ($incWxV) {
        Write-Host ("  Phone Link   未启用（清单就绪：v4 {0} / v6 {1} 条；setup -IncludePhoneLink 才并入）" -f `
            @(Get-PhoneLinkExtra IPv4).Count, @(Get-PhoneLinkExtra IPv6).Count) -ForegroundColor DarkGray
    }

    # ---- 5. 覆盖对账（我们写的每一条，内核最终是否真的选它）----
    # 前面几节看的是「表里有没有这条」，这一节问的是「内核给这个目的地选的是不是这条」。
    # 两者会不一致：更具体的 TUN/VPN 规则、Hyper-V 默认交换机、用户自己加的 /32 都会把我们的条目盖掉，
    # 而路由表里那条仍然在、计数仍然是满的 —— 这正是「数字全绿但流量没走对」的来源。
    Write-Host ''
    Write-Host '== 5. 覆盖对账（内核最终会选哪条路由）==' -ForegroundColor Cyan
    $covTotal = 0
    $covBad = 0
    # 补充段（微信 / Phone Link）单独计数，不并进主 CN 覆盖率
    $covTotalEx = 0
    $covBadEx = 0
    $covRows = New-Object System.Collections.Generic.List[object]
    $v6 = Get-Uplink IPv6
    if ($r3Paused) {
        Write-Host '  已跳过：exit node 未启用，国内路由已按 R3 自动摘除。本段判定的是「内核是否选用本工具写入的路由」，' -ForegroundColor DarkGray
        Write-Host '  路由不在表中时该判据恒为真，核对结果不具备判别力。' -ForegroundColor DarkGray
    } elseif (-not $exitOn) {
        # exit node 没接管、state 又没记暂停：要么是 -Force 硬铺的，要么 state 丢了
        Write-Host '  已跳过：exit node 未接管默认路由 —— 内核本来就走物理网卡，这一节判据恒真，跑出来没有意义。' -ForegroundColor DarkGray
        Write-Host '  条数结论不受影响；恢复分流：重开 exit node，或执行一次 apply。' -ForegroundColor DarkGray
    } elseif (-not $api) {
        Write-Host '  已跳过（IP Helper API 不可用，或用了 -LegacyNetsh）：这节要逐条问内核，netsh 慢到不可用' -ForegroundColor DarkGray
    } else {
        $targets2 = @(Select-CoverageTarget -N $SampleN -Full:$Full)
        $n4 = @($targets2 | Where-Object { -not $_.Extra -and $_.Family -eq 'IPv4' }).Count
        $n6 = @($targets2 | Where-Object { -not $_.Extra -and $_.Family -eq 'IPv6' }).Count
        $nEx = @($targets2 | Where-Object { $_.Extra }).Count
        $exTxt = ''
        if ($nEx -gt 0) {
            # 补充段按来源分列：两个来源条数差一个量级，混成「补充段 N 条」时读者看不出哪份清单占了多少
            $exTxt = '；补充段 {0} 条全量（{1}）' -f $nEx, (
                (@($targets2 | Where-Object { $_.Extra } | Group-Object Source |
                    ForEach-Object { '{0} {1}' -f $_.Name, $_.Count })) -join ' / ')
        }
        $scopeTxt = if ($Full) { '全量' } else { '抽样 {0} 条' -f ($n4 + $n6) }
        Write-Host ("  {0}（v4 {1} / v6 {2}{3}）" -f $scopeTxt, $n4, $n6, $exTxt) -ForegroundColor DarkGray
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        foreach ($t in $targets2) {
            $up = if ($t.Family -eq 'IPv4') { $v4 } else { $v6 }
            # 该族没有上行（例如没有 IPv6 网关）时不计入分母：没有可比对的参照
            if (-not $up) { continue }
            # 主 CN 段与补充段分开计数：补充段只有几十条，混进主段分母会把主段覆盖率算偏，
            # 也让人分不清「国家级清单漏了」和「某 App 的快照过期了」。
            if ($t.Extra) { $covTotalEx++ } else { $covTotal++ }
            $d = $api::BestRouteDetail($t.Dest)
            # 内核给不出结果（黑洞/未分配地址）按「问不到」处理，不算冲突 —— 这类地址本来就没有真实流量
            if (-not $d) { continue }
            $f = $d.Split('|')
            $hitIf = [int]$f[0]; $hitHop = $f[1]; $hitPfx = $f[2]
            if ($hitIf -eq [int]$up.IfIndex -and (Format-NextHop $hitHop) -eq (Format-NextHop $up.NextHop)) { continue }
            if ($t.Extra) { $covBadEx++ } else { $covBad++ }
            if ($covRows.Count -lt 20) {
                $covRows.Add([pscustomobject]@{
                    Prefix = $t.Prefix; Dest = $t.Dest; Extra = $t.Extra; Source = $t.Source
                    HitPfx = $hitPfx; HitIf = $hitIf; HitHop = $hitHop
                })
            }
        }
        $sw.Stop()
        Write-Host ("  结果：核对 {0} 条，命中物理网卡 {1}，被别的规则抢走 {2}（{3:N0} ms）" -f `
            $covTotal, ($covTotal - $covBad), $covBad, $sw.Elapsed.TotalMilliseconds) `
            -ForegroundColor $(if ($covBad -eq 0) { 'Green' } else { 'Yellow' })
        if ($covTotalEx -gt 0) {
            Write-Host ("        补充段 {0} 条，命中物理网卡 {1}，被抢走 {2}（不计入上面的主段覆盖率）" -f `
                $covTotalEx, ($covTotalEx - $covBadEx), $covBadEx) `
                -ForegroundColor $(if ($covBadEx -eq 0) { 'Green' } else { 'Yellow' })
        }
        foreach ($r in $covRows) {
            $alias = if ($names[$r.HitIf]) { $names[$r.HitIf] } else { 'if {0}' -f $r.HitIf }
            $hopTxt = if ($r.HitHop -eq '0.0.0.0' -or $r.HitHop -eq '::') { '直连' } else { $r.HitHop }
            $tag = if ($r.Extra) { '  （{0}补充段）' -f $r.Source } else { '' }
            Write-Host ('  ✗ ' + (Format-Cell $r.Prefix 26) + ' 实际命中 ' + $r.HitPfx +
                ' → ' + $alias + ' (if ' + $r.HitIf + ') gw ' + $hopTxt + $tag) -ForegroundColor Yellow
        }
        if (($covBad + $covBadEx) -gt $covRows.Count) {
            Write-Host ("  … 另有 {0} 条同类情况未逐条列出（-Full 也不逐条，只计数）" -f (($covBad + $covBadEx) - $covRows.Count)) -ForegroundColor DarkGray
        }
        if (($covBad + $covBadEx) -gt 0) {
            Write-Host '  ↳ 这些段实际走别的接口。TUN/VPN（Clash、WireGuard、Hyper-V 默认交换机）抢同前缀属正常；' -ForegroundColor DarkYellow
            Write-Host '    若不该被抢，查那条更具体前缀的接口与网关，它比我们的条目更长所以优先。' -ForegroundColor DarkYellow
        }
    }

    # ---- 6. 结论 ----
    Write-Host ''
    Write-Host '== 6. 结论 ==' -ForegroundColor Cyan
    $table = Get-RouteTable IPv4
    $cn = @(Get-CnPrefixes IPv4)
    $okCnt = @($cn | Where-Object {
        $table[$_] -and [int]$table[$_].ifIndex -eq $v4.IfIndex -and
        (Format-NextHop $table[$_].NextHop) -eq (Format-NextHop $v4.NextHop)
    }).Count
    Write-Host ("  路由    国内 {0}/{1} 条指向 {2}（gw {3}）" -f $okCnt, $cn.Count, $v4.Alias, $v4.NextHop)
    # 补充网段单独一行：启用时才算数、才报数；没启用就不提，免得读者把两个口径混成一个
    if ($incWxV) {
        $wx4c = @(Get-WechatExtra IPv4)
        if ($wx4c.Count -gt 0) {
            $okWx = @($wx4c | Where-Object {
                $table[$_] -and [int]$table[$_].ifIndex -eq $v4.IfIndex -and
                (Format-NextHop $table[$_].NextHop) -eq (Format-NextHop $v4.NextHop) }).Count
            Write-Host ("  路由    微信补充 {0}/{1} 条指向 {2}（可选扩展，已启用）" -f $okWx, $wx4c.Count, $v4.Alias)
            if ($r3Paused) { Write-Host '          （已随暂停摘除，属预期）' -ForegroundColor DarkGray }
        }
    }
    if ($incPlV) {
        $pl4c = @(Get-PhoneLinkExtra IPv4)
        if ($pl4c.Count -gt 0) {
            $okPl = @($pl4c | Where-Object {
                $table[$_] -and [int]$table[$_].ifIndex -eq $v4.IfIndex -and
                (Format-NextHop $table[$_].NextHop) -eq (Format-NextHop $v4.NextHop) }).Count
            Write-Host ("  路由    Phone Link 补充 {0}/{1} 条指向 {2}（可选扩展，已启用）" -f $okPl, $pl4c.Count, $v4.Alias)
            if ($r3Paused) { Write-Host '          （已随暂停摘除，属预期）' -ForegroundColor DarkGray }
        }
    }

    # 覆盖对账单独一行：条目数字绿了、流量却没走对，最常见的原因就在这一行里。
    # 补充段的核对结果附在后面，不并进主 CN 段的比分母。
    if ($covTotal -gt 0 -or $covTotalEx -gt 0) {
        $covTxt = if ($covBad -eq 0) { "核对 {0} 条，全部命中物理网卡" -f $covTotal }
                  else { "核对 {0} 条，{1} 条被别的规则抢走" -f $covTotal, $covBad }
        $exCov = if ($covTotalEx -gt 0) {
            '；补充段 {0} 条，{1} 条被抢' -f $covTotalEx, $covBadEx
        } else { '' }
        $covTip = if ((($covBad + $covBadEx) -gt 0) -and -not $Strict) { '（要让它非 0 退出用 -Strict）' } else { '' }
        Write-Host ("  覆盖    {0}{1}{2}" -f $covTxt, $exCov, $covTip) `
            -ForegroundColor $(if (($covBad + $covBadEx) -eq 0) { 'Green' } else { 'Yellow' })
    }

    if ($dom) {
        if ($dom.Ok) {
            Write-Host ("  出站    国内 ok，公网 IP {0}" -f $dom.Ip) -ForegroundColor Green
        } elseif ($dom.Error -match 'blocked|10013|forbidden') {
            Write-Host '  出站    国内被 killswitch 拦住（路由写对了也出不去）' -ForegroundColor Red
        } else {
            Write-Host ("  出站    国内失败：{0}" -f $dom.Error) -ForegroundColor Red
        }
    }
    if ($overseas) {
        if ($overseas.Ok) {
            Write-Host ("          海外 ok，公网 IP {0}" -f $overseas.Ip) -ForegroundColor Green
        } else {
            Write-Host ("          海外失败：{0}" -f $overseas.Error) -ForegroundColor Red
        }
    }

    # IPv6 默认路由归属：本工具不写 ::/0，但它决定「海外 IPv6 是否也经 exit node」。
    # 只在 exit node 开着、却由别的接口赢下默认路由时告警；其余属预期，只报一行灰字。
    $d6 = Get-DefaultRoute6 -Uplink6 $v6 -Api $api -Names $names
    if ($d6) {
        if ($d6.Owner -eq 'none') {
            Write-Host ("  IPv6  {0}" -f $d6.Text) -ForegroundColor DarkGray
        } elseif ($exitOn -and $d6.Owner -ne 'tailscale') {
            Write-Host ("  IPv6  ⚠ {0} —— 海外 IPv6 未经 exit node，从物理链路直出" -f $d6.Text) -ForegroundColor Yellow
            Write-Host '          成因：exit node 未接管 IPv6 默认路由（Tailscale 侧未下发 ::/0，或只接管了 IPv4）。' -ForegroundColor Yellow
            Write-Host '          处置：本工具不写这条路由；需要 IPv6 也经 exit node 时，在 Tailscale 管理台确认 exit node 的 IPv6 路由可用。' -ForegroundColor Yellow
        } else {
            $suf6 = if ($exitOn) { '海外 IPv6 经 exit node' } else { 'exit node 未启用，IPv6 直出属预期' }
            Write-Host ("  IPv6  {0} —— {1}" -f $d6.Text, $suf6) -ForegroundColor DarkGray
        }
    }

    if ($r3Paused -and -not $exitOn) {
        # 这是「工具按设计把路由摘了」，不是「路由没写全」—— 不应引导用户执行 apply
        Write-Host ("  判定    ✅ 已按「exit node 关闭自动摘路由」暂停：国内 {0} 条路由已摘除，属预期结果；重开 exit node 后自动写回" -f $cn.Count) -ForegroundColor Green
    } elseif ($r3Paused) {
        if ($cn.Count -gt 0 -and $okCnt -ge $cn.Count) {
            # state 记着暂停、实际路由全在：以实测为准
            Write-Host ("  判定    ✅ 分流已恢复（{0}/{0} 条在位）；state 内暂停标记尚未清除，下一轮 apply 会覆盖" -f $cn.Count) -ForegroundColor Green
        } else {
            Write-Host ("  判定    ⏳ exit node 已恢复，国内路由尚未写回（{0}/{1}）；watch 下一轮自动写回，需立即恢复可执行一次 apply" -f $okCnt, $cn.Count) -ForegroundColor Yellow
        }
    } elseif ($dom -and $overseas -and $dom.Ok -and $overseas.Ok) {
        if ($okCnt -eq 0) {
            # 最常见也最容易被误读的情况：还没 apply，国内也一起绕到海外了
            Write-Host '  判定    ⚠ 国内路由一条都没写 —— 现在所有流量（含国内）都从 exit node 出去，所以两个方向 IP 相同' -ForegroundColor Yellow
            Write-Host '          先 apply 做分流，再回来看这一行。' -ForegroundColor Yellow
        } elseif ($dom.Ip -eq $overseas.Ip) {
            # 先判「这个国内探针本身有没有走国内」。探针打的是域名，域名解析到境外地址时
            # 这次对比就是无效的 —— 别把 DNS 问题说成 exit node 没接管（实测 myip.ipip.net
            # 会解析到境外 Linode 节点，于是「国内」请求其实是从 exit node 出去的）。
            $probeHost = ''
            try { $probeHost = ([Uri]$dom.Via).Host } catch { }
            $probeIp = ''
            $probeIf = -1
            if ($probeHost) {
                $pa = @([System.Net.Dns]::GetHostAddresses($probeHost) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
                if ($pa.Count -gt 0) {
                    $probeIp = $pa[0].ToString()
                    if ($api) {
                        $br = $api::BestRouteFor($probeIp)
                        if ($br) { $probeIf = [int]($br.Split('|')[0]) }
                    } else {
                        $r = Find-NetRoute -RemoteIPAddress $probeIp -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($r) { $probeIf = [int]$r.InterfaceIndex }
                    }
                }
            }
            if ($probeIf -ge 0 -and ($names[$probeIf] -match 'Tailscale')) {
                Write-Host ("  判定    ⚠ 国内探针未命中预期路径：{0} 解析至 {1}，该地址不在国内清单内，命中默认路由（exit node）" -f $probeHost, $probeIp) -ForegroundColor Yellow
                Write-Host '          成因：端点由 CDN 承载，解析结果取决于当前 DNS；物理网卡采用境外解析器时，就近节点落在海外。' -ForegroundColor Yellow
                Write-Host '          影响：本次出口 IP 不参与分流判定；分流是否成立，以物理链路直连结果与覆盖对账为准。' -ForegroundColor Yellow
                Write-Host '          处置：选用单 A 记录、解析落在国内的端点（主端点即按此标准选取）。' -ForegroundColor Yellow
            } else {
                Write-Host '  判定    ⚠ 路由已写但两个方向出口 IP 相同：exit node 没真正接管默认路由，或它与家宽是同一条出口线路' -ForegroundColor Yellow
            }
        } else {
            Write-Host '  判定    ✅ 国内走本地家宽、海外走 exit node，两条路径确实分开' -ForegroundColor Green
        }
    } elseif ($dom -and (-not $dom.Ok) -and $bypass.State -eq 'blocked') {
        Write-Host '  判定    ❌ 配置对但走不通：killswitch 仍在拦物理链路，国内流量实际出不去' -ForegroundColor Red
    } elseif ($dom -and (-not $dom.Ok)) {
        # 以前这里什么都不说，只留下「下一步 apply」—— 把「探针端点挂了」误导成「路由没写」
        Write-Host ("  判定    ⚠ 国内出口未测通：{0}" -f $dom.Error) -ForegroundColor Yellow
        Write-Host '          物理链路直连正常，故障更可能出在查询端点一侧，而非分流配置。' -ForegroundColor Yellow
    } elseif ($dom -and $dom.Ok -and $okCnt -lt $cn.Count) {
        Write-Host ("  判定    ⚠ 国内能出去，但路由没写全（{0}/{1}），执行一次 apply 补齐" -f $okCnt, $cn.Count) -ForegroundColor Yellow
    }

    # 下一步建议：只在确实还没配好、或用户主动跳过实测时给，避免每次唠叨
    if ($r3Paused -and -not $exitOn) {
        Write-Host '  下一步  重开 exit node（Tailscale 里选回节点），watch 下一轮自动写回 —— 不需要 apply' -ForegroundColor DarkGray
    } elseif ($okCnt -eq 0) {
        Write-Host '  下一步  tailnetsplit.ps1 apply（需管理员）写入国内路由' -ForegroundColor Yellow
    } elseif ($okCnt -lt $cn.Count) {
        Write-Host '  下一步  再次执行 apply 补齐差量' -ForegroundColor Yellow
    } elseif ($NoProbe) {
        Write-Host '  下一步  verify（去掉 -NoProbe）看两个方向的真实公网 IP' -ForegroundColor DarkGray
    }
    # -Strict 只在明确要求时改变退出码：默认让 verify 保持「看一眼」的定位。
    # 计数含补充段 —— 补充段被抢走同样意味着那条流量没按预期走，不该因为它不在主清单里就漏判。
    if ($Strict -and (($covBad + $covBadEx) -gt 0)) {
        $script:ExitCode = 1
        Write-Host ("  -Strict：覆盖异常 {0} 条（主段 {1} / 补充段 {2}），退出码 1" -f ($covBad + $covBadEx), $covBad, $covBadEx) -ForegroundColor Yellow
    }
    Write-Host ''
}

function Invoke-Log {
    <# 看日志尾部。排查时真正有用的是 [WARN] / [ERROR] 那几行，所以按级别上色。 #>
    if (-not (Test-Path -LiteralPath $script:LogFile)) {
        Write-Host ("还没有日志文件：{0}" -f $script:LogFile) -ForegroundColor Yellow
        Write-Host '执行一次 status / apply 就会生成。'
        return
    }
    $take = [Math]::Max(1, $Lines)
    # 用 -Tail：watch 常驻后日志会长到几万行，整文件读会明显变慢
    $tail = @(Get-Content -LiteralPath $script:LogFile -Tail $take -Encoding utf8 -ErrorAction SilentlyContinue)
    Write-Host ''
    Write-Host ("== {0}" -f $script:LogFile) -ForegroundColor Cyan
    Write-Host ("   最后 {0} 行（-Lines 可改）" -f $tail.Count) -ForegroundColor DarkGray
    foreach ($line in $tail) {
        $c = if ($line -match '\[ERROR\]') { 'Red' } elseif ($line -match '\[WARN\]') { 'Yellow' } else { 'Gray' }
        Write-Host ("  {0}" -f $line) -ForegroundColor $c
    }
    Write-Host ''
    Write-Host ("  只看告警：Get-Content '{0}' -Tail 300 | Select-String 'WARN|ERROR'" -f $script:LogFile) -ForegroundColor DarkGray
    Write-Host ("  结构化状态：{0}" -f $script:StateFile) -ForegroundColor DarkGray
    Write-Host ''
}

# ---------------------------------------------------------------- 计划任务 / 守护

function Resolve-StableHost {
    <# 选一个「开机时一定还在」的解释器。
       当前进程可能是沙箱/临时环境里的 pwsh（本工具自己就常被别的 agent 在
       sandbox_runtime 下拉起），把那种路径写进计划任务，开机时会指向一个
       不存在或已被清理的文件 —— 任务看起来注册成功，实际永远起不来。 #>
    $cands = @(
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'PowerShell\7\pwsh.exe'),
        (Join-Path $env:USERPROFILE 'scoop\shims\pwsh.exe'),
        (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $self = (Get-Process -Id $PID).Path
    if ($self -and $self -notmatch 'sandbox_runtime|[\\/]Temp[\\/]') { return $self }
    return $null
}

function Invoke-TaskInstall {
    # 解释器必须是系统里长期存在的那个，不能直接用当前进程路径（可能是沙箱）
    $hostExe = Resolve-StableHost
    if (-not $hostExe) {
        Write-Log '找不到可长期使用的 PowerShell（当前进程在沙箱/临时路径）。请在普通终端里跑 task-install。' 'ERROR'
        throw '没有稳定的宿主解释器，task-install 已中止。'
    }
    # 必须带 -AutoUnlock：没打补丁的机器上，重启后 killswitch 会跟着 exit node 回来，
    # 此时 watch 里的 apply 会被 killswitch 检查拒绝，自动分流永远恢复不了。
    # 打了补丁的机器不会进入 blocked 状态，这段逻辑自然不触发。
    # 上行网卡：显式指定优先；没指定就固化「此刻自动探测到的那块」。
    # 为什么要固化：任务是 SYSTEM 身份在开机时拉起，环境跟当前用户会话不同，
    # 多网卡机器上 Get-Uplink 可能挑到另一块（比如没插线的那块先被枚举）。
    # 与其让用户去 Get-NetAdapter 里猜网卡名，不如把他当前这台机器上已经
    # 验证可用的选择直接写死进任务参数。
    $extra = ''
    $uplinkName = $UplinkAlias
    if (-not $uplinkName) {
        $u = Get-Uplink IPv4
        if ($u) { $uplinkName = $u.Alias }
    }
    if ($uplinkName) { $extra += (' -UplinkAlias "{0}"' -f $uplinkName) }
    if ($LegacyNetsh) { $extra += ' -LegacyNetsh' }
    # 刻意不把 -IncludeWechat / -IncludePhoneLink 固化进任务参数。它们和 state.json 会成为两个真相源：
    # 任务里写着 -IncludeWechat 的话，用户之后跑 apply -IncludeWechat:$false 也没用 ——
    # watch 每轮按参数走，重启后又被拉回开启。所以统一让 watch 读 state.json，
    # 现在的 apply 会把两个开关都落盘，切完下一个巡检周期自动生效，不用重装任务。
    $action = New-ScheduledTaskAction -Execute $hostExe -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action watch -IntervalSeconds {1} -AutoUnlock{2}' -f $PSCommandPath, $IntervalSeconds, $extra)
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
    try {
        Register-ScheduledTask -TaskName 'TailnetSplit' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Log ("注册计划任务失败：{0}" -f $_.Exception.Message) 'ERROR'
        throw
    }
    # 只看注册返回不够：回查任务文件是否真的落盘
    $chkFile = Join-Path $env:WINDIR 'System32\Tasks\TailnetSplit'
    if (-not (Test-Path -LiteralPath $chkFile)) {
        Write-Log 'Register-ScheduledTask 没报错，但任务文件不存在；请用管理员打开 taskschd.msc 确认。' 'ERROR'
        throw '计划任务回查失败'
    }
    Write-Log ("已注册计划任务 TailnetSplit（{0} 以 SYSTEM 身份常驻 watch，带 -AutoUnlock）" -f $hostExe)

    # Register-ScheduledTask 建 SYSTEM 任务时，任务文件（System32\Tasks\TailnetSplit）的
    # ACL 只给 SYSTEM + Administrators。普通权限下 Get-ScheduledTask / schtasks / Test-Path
    # 一律查不到（甚至直接 Access denied），于是 status 只能报「未注册」，用户以为自己没装上。
    # 实际任务一直在跑，纯属可见性问题。这里补一条 Authenticated Users 读权限。
    try {
        $taskFile = Join-Path $env:WINDIR 'System32\Tasks\TailnetSplit'
        if (Test-Path -LiteralPath $taskFile) {
            $acl = Get-Acl -LiteralPath $taskFile
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule('Authenticated Users', 'Read', 'Allow')
            $acl.AddAccessRule($rule)
            Set-Acl -LiteralPath $taskFile -AclObject $acl
            Write-Log '已给任务文件补 Authenticated Users 读权限（否则普通用户看不到这个任务）'
        }
    } catch {
        Write-Log ("补任务文件读权限失败（不影响运行，只是普通用户查不到）：{0}" -f $_.Exception.Message) 'WARN'
    }

    # 换掉正在跑的旧 watch。Register-ScheduledTask -Force 只改任务定义，不替换已经在运行的
    # 解释器进程 —— 那个进程会一直加载着旧脚本，直到下次重启机器。用户跑 task-install 的预期是
    # 「应用最新配置」，所以这里显式结束旧进程、再由任务拉起，并回读新 PID 当证据。
    $wx = {
        param($Odd)
        @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessId -ne $Odd -and ($_.Name -eq 'pwsh.exe' -or $_.Name -eq 'powershell.exe') -and
            $_.CommandLine -and $_.CommandLine -match '-Action\s+watch' -and $_.CommandLine -match 'tailnetsplit\.ps1'
        })
    }
    $oldWatch = & $wx $PID
    foreach ($p in $oldWatch) {
        Write-Log ("结束旧 watch 进程 PID {0}（不结束的话它会一直跑旧脚本，直到重启机器）" -f $p.ProcessId)
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    if ($oldWatch.Count -gt 0) { Start-Sleep -Seconds 2 }
    Start-ScheduledTask -TaskName 'TailnetSplit' -ErrorAction SilentlyContinue
    $newWatch = @()
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Seconds 1
        $newWatch = & $wx $PID
        if ($newWatch.Count -gt 0) { break }
    }
    if ($newWatch.Count -gt 0) {
        Write-Log ("watch 已用新脚本拉起（PID {0}）" -f (($newWatch | ForEach-Object { $_.ProcessId }) -join ', '))
    } else {
        Write-Log '没能确认新 watch 起来：跑 status 看「开机守护任务」，或管理员终端 Start-ScheduledTask -TaskName TailnetSplit。' 'WARN'
    }

    if ($uplinkName) {
        Write-Log ("已锁定上行网卡：{0}（开机后 SYSTEM 环境直接用它；万一它不可用，watch 会自动回退探测别的网卡，换回来也会自动切回）" -f $uplinkName)
    } else {
        Write-Log '当前探测不到 IPv4 上行，任务未锁定网卡，开机后由 watch 自动探测。' 'WARN'
    }
    Write-Log '原始（未打补丁）机器上，开机后若 killswitch 拦路，watch 会自己解锁；打了补丁则不会触发。'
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
        Write-Log ("解锁成功：物理链路直连可用（{0}）" -f $t.Detail)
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
    $noV6Logged = $false
    $noFbLogged = $false
    $lastKillAttempt = [datetime]::MinValue
    $fails = 0
    $sleep = $IntervalSeconds
    $rounds = 0
    try {
        while ($true) {
            $rounds++
            # 每轮都写一次心跳，位置在所有提前 continue（暂停中、没有上行）之前：
            # status 问的是「还在转吗」，不是「这轮干了活吗」，写在判断之后会让空转的 watch 误报停滞。
            Set-Heartbeat -Rounds $rounds -Sig $last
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
                # 锁定的上行（-UplinkAlias）失效、已回退自动探测：只在状态变化时提示一次，
                # 否则换了网卡的这台机器会每个巡检周期刷一行。
                $fbNote = Get-UplinkNote $v4
                if ($fbNote) {
                    if (-not $noFbLogged) { Write-Log ("上行回退：{0}；换回原网卡会自动恢复。" -f $fbNote) 'WARN'; $noFbLogged = $true; $last = '' }
                } elseif ($noFbLogged) {
                    Write-Log '锁定的上行已恢复，切回锁定网卡'; $noFbLogged = $false; $last = ''
                }
                # IPv6 是可选能力：无 IPv6 网关时只降级处理 IPv4，并且只在状态变化时提示一次。
                # Get-Uplink 本身不再写日志（它每分钟会被调用多次），避免日志被重复 INFO 刷屏。
                if ($v6) {
                    if ($noV6Logged) { Write-Log 'IPv6 上行恢复（有 IPv6 网关），恢复写入 IPv6 国内路由'; $noV6Logged = $false; $last = '' }
                } elseif (-not $noV6Logged) {
                    Write-Log '当前没有 IPv6 网关：本轮只处理 IPv4，IPv6 目的地走 exit node' 'INFO'
                    $noV6Logged = $true
                }
                $sig = New-StateSignature -V4 $v4 -V6 $v6 -Ts $ts
                # 必须先解锁再写路由。没打补丁的机器上，Invoke-Apply 一旦测到 killswitch 就 throw，
                # 这段原先排在 apply 之后，throw 直接跳进 catch，AutoUnlock 永远轮不到执行 ——
                # 表现就是「装了开机任务、日志一直刷 ERROR、分流永远不生效」。
                if ($AutoUnlock) {
                    $bypass = Test-EgressBypass -Uplink $v4 -TimeoutMs 2000
                    if ($bypass.State -eq 'blocked' -and ((Get-Date) - $lastKillAttempt).TotalMinutes -ge 1) {
                        $lastKillAttempt = Get-Date
                        Write-Log '物理链路被 killswitch 拦截，先解锁再写路由…' 'WARN'
                        Invoke-Unlock
                        $sig = New-StateSignature -V4 (Get-Uplink IPv4) -V6 (Get-Uplink IPv6) -Ts (Get-TailscaleState)
                    }
                }
                if ($sig -ne $last) {
                    Write-Log ("拓扑变化，重算（exit node={0}, 上行={1}/{2}）" -f $ts.ExitNodeName, $v4.Alias, $v4.NextHop)
                    Invoke-Apply -Quiet
                    $last = New-StateSignature -V4 (Get-Uplink IPv4) -V6 (Get-Uplink IPv6) -Ts (Get-TailscaleState)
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
    } finally {
        # 退出路径（异常跳出循环、被任务计划程序结束前的正常返回）也留一次，免得 status 永远停在旧时间
        Set-Heartbeat -Rounds $rounds -Sig $last -Stopped
    }
}

# ---------------------------------------------------------------- DNS 分流

function Get-TailnetInfo {
    <# 返回 tailnet 后缀 + 本机在 tailnet 里的 FQDN。
       本机的 tailnet 名字可以被 `tailscale set --hostname` 或管理后台改掉，跟 $env:COMPUTERNAME
       未必一致，所以下面做 MagicDNS 自检必须用这里的 FQDN，不能拿计算机名自己拼 ——
       拼错会解析失败，被误判成「MagicDNS 已失效」而把 NRPT 规则撤掉。 #>
    $r = @{ Suffix = $null; SelfFqdn = $null }
    try {
        $j = & tailscale status --json 2>$null | ConvertFrom-Json
        $dns = $j.Self.DNSName                                  # self.example-tailnet.ts.net.
        if ($dns -and $dns.Contains('.')) {
            $fqdn = $dns.TrimEnd('.')
            $r.SelfFqdn = $fqdn
            $r.Suffix   = '.' + (($fqdn -split '\.', 2)[1])      # .example-tailnet.ts.net
        }
    } catch { }
    return $r
}

function Test-DnsUdp {
    <# 直接发一个 UDP DNS 查询，超时内收到任意响应就算通。
       为什么不用 Resolve-DnsName：实测 accept-dns=false 之后这个 cmdlet 单次要 4.6~6.7 秒，
       而 100.100.100.100 的 UDP 响应只要 2ms —— 慢在 cmdlet，不在 DNS 本身。 #>
    param([string]$Server, [string]$Name, [int]$TimeoutMs = 1500)
    $udp = $null
    try {
        $bytes = New-Object System.Collections.Generic.List[byte]
        # 12 字节头部：任意 ID + 标准查询 + QDCOUNT=1
        foreach ($b in @(0x6a, 0x7b, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)) { $bytes.Add([byte]$b) }
        foreach ($part in $Name.TrimEnd('.').Split('.')) {
            $b = [Text.Encoding]::ASCII.GetBytes($part)
            $bytes.Add([byte]$b.Length)
            foreach ($x in $b) { $bytes.Add($x) }
        }
        $bytes.Add([byte]0)
        foreach ($b in @(0x00, 0x01, 0x00, 0x01)) { $bytes.Add([byte]$b) }   # QTYPE=A, QCLASS=IN
        $query = $bytes.ToArray()

        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = $TimeoutMs
        $ep = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($Server)), 53
        [void]$udp.Send($query, $query.Length, $ep)
        $remote = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
        $resp = $udp.Receive([ref]$remote)
        return [bool]($resp -and $resp.Length -ge 12)
    } catch {
        return $false
    } finally {
        if ($udp) { try { $udp.Close() } catch { } }
    }
}

function Save-DnsBackup {
    <# 只备份一次：记录第一次 dns-domestic 之前网卡上的真实 DNS。
       之后再跑不能覆盖，否则会把「已经被我们改成 223.5.5.5」的值当成原始值存下来。 #>
    param($Uplink)
    if (Test-Path -LiteralPath $script:DnsBackupFile) { return }
    try {
        $cur = @((Get-DnsClientServerAddress -InterfaceIndex $Uplink.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
        $corp = $true
        try { $corp = [bool](& tailscale debug prefs 2>$null | ConvertFrom-Json).CorpDNS } catch { }
        $backup = [pscustomobject]@{
            ifIndex         = [int]$Uplink.IfIndex
            alias           = $Uplink.Alias
            serverAddresses = $cur
            corpDns         = $corp
            savedAt         = (Get-Date).ToString('o')
        }
        Write-JsonAtomic -Path $script:DnsBackupFile -Object $backup -Depth 4
        $mode = if ($corp) { 'Tailscale 接管中' } else { '原本就不接管' }
        Write-Log ("已备份原 DNS：{0}（{1}，{2}）" -f ($cur -join ', '), $mode, $Uplink.Alias)
    } catch {
        Write-Log ("没能备份原 DNS（{0}），dns-restore 会退回「重置为 DHCP」。" -f $_.Exception.Message) 'WARN'
    }
}

function Get-CnDomains {
    <# 读 data\cn-domains.txt：一行一个后缀，# 开头为注释。去掉前导点、去重保序。 #>
    if (-not (Test-Path -LiteralPath $script:CnDomainFile)) { return @() }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($line in (Get-Content -LiteralPath $script:CnDomainFile -Encoding utf8 -ErrorAction SilentlyContinue)) {
        $d = $line.Trim()
        if (-not $d -or $d.StartsWith('#')) { continue }
        $d = $d.TrimStart('.')
        if ($d -and $seen.Add($d)) { $out.Add($d) }
    }
    return @($out)
}

function Invoke-DnsDomestic {
    <# 分域解析：Tailscale 继续接管 DNS（它自己的 `{.}` catch-all 指向 100.100.100.100，
       海外域名经 exit node 解析、不被污染），再叠加一批「国内域名后缀 -> 国内 DNS」的 NRPT 规则。
       NRPT 按最长后缀匹配，国内域名优先命中国内解析器、拿到国内 IP，才能命中国内路由。

       为什么不关 accept-dns、不改网卡 DNS：
       旧版是全局切 DNS，而且只改了 IPv4；IPv6 的 DNS 仍指向家用路由器，
       结果 Google 被解析到 185.45.5.35（污染）——实测踩过。只加白名单就没有这个坑。 #>
    $v4 = Get-Uplink IPv4
    if (-not $v4) { throw '找不到上行网卡' }
    $domains = Get-CnDomains
    if ($domains.Count -eq 0) { throw ("国内域名清单为空或不存在：{0}" -f $script:CnDomainFile) }
    $domDns = @($DnsServers)[0]

    Write-Log ("上行 {0}；国内域名后缀 {1} 条；国内 DNS {2}" -f $v4.Alias, $domains.Count, $domDns)

    # 防呆：写之前先确认国内 DNS 真的可达。
    # NRPT 匹配后不会回退默认 DNS；实测黑洞状态下单次查询要 16.6 秒才失败
    #（本机日志 state/probe-nrpt-timeout.log，未入库），一旦写进去，这些后缀等于被整个关掉。
    if (-not $DryRun) {
        $t0 = Get-Date
        $reachable = Test-DnsUdp -Server $domDns -Name 'www.baidu.com' -TimeoutMs 2000
        $pms = [int]((Get-Date) - $t0).TotalMilliseconds
        if (-not $reachable) {
            throw ("国内 DNS {0} 在 {1} ms 内没有响应，已拒绝写入 NRPT：命中的国内域名会卡十几秒才失败，且不会回退默认 DNS。请先确认网络，或用 -DnsServers 指定可达的解析器。" -f $domDns, $pms)
        }
        Write-Log ("国内 DNS 预检通过：{0} 在 {1} ms 内响应。" -f $domDns, $pms)
    }

    if ($DryRun) {
        Write-Log '[dry-run] 保持 Tailscale 接管 DNS（海外域名继续经 exit node 解析）'
        Write-Log ("[dry-run] 重建 {0} 条 NRPT 规则：国内后缀 -> {1}" -f $domains.Count, $domDns)
        Write-Log ("[dry-run] 抽样：{0}" -f (($domains | Select-Object -First 6 | ForEach-Object { '.' + $_ }) -join ', '))
        return
    }

    # 1) 确保 Tailscale 接管 DNS —— 它的 catch-all 是海外域名「不被污染」的保证
    $corp = $true
    try { $corp = [bool](& tailscale debug prefs 2>$null | ConvertFrom-Json).CorpDNS } catch { }
    if (-not $corp) {
        & tailscale set --accept-dns=true | Out-Null
        Write-Log 'accept-dns 原为 false，已打开：海外域名继续经 exit node 解析，避免被国内 DNS 污染。'
    }

    # 2) 清掉旧版留下的全局国内 DNS 与 MagicDNS 规则（新方案不需要它们，留着反而让 IPv6 继续被污染）
    $stale = @((Get-DnsClientServerAddress -InterfaceIndex $v4.IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses |
        Where-Object { $_ -in @($DnsServers) })
    if ($stale.Count -gt 0) {
        Set-DnsClientServerAddress -InterfaceIndex $v4.IfIndex -ResetServerAddresses
        Write-Log ("网卡 {0} 上残留旧版的国内 DNS（{1}），已重置为自动获取。" -f $v4.Alias, ($stale -join ', '))
    }
    Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object DisplayName -eq 'TailnetSplit-MagicDNS' |
        Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue

    # 3) 幂等重建：按 Namespace 算差量，已存在的跳过，重复跑不会重写上百条
    $want = @{}
    foreach ($d in $domains) { $want['.' + $d] = $d }
    $have = @{}
    foreach ($r in @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like ($script:CnRulePrefix + '*') })) {
        foreach ($ns in @($r.Namespace)) { $have[$ns] = $r }
    }

    $removed = 0
    foreach ($ns in @($have.Keys)) {
        if (-not $want.ContainsKey($ns)) {
            $have[$ns] | Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue
            $removed++
        }
    }
    $added = 0
    foreach ($d in $domains) {
        $ns = '.' + $d
        if ($have.ContainsKey($ns)) { continue }
        Add-DnsClientNrptRule -Namespace $ns -NameServers $domDns -DisplayName ($script:CnRulePrefix + $d) -ErrorAction SilentlyContinue | Out-Null
        $added++
    }
    Write-Log ("NRPT 规则：新增 {0} 条，删除 {1} 条，当前应有 {2} 条。" -f $added, $removed, $want.Count)

    if ($added -eq 0 -and $removed -eq 0) {
        # 清单没变、规则已经在位：既不用刷缓存也不用再抽样，直接返回
        Write-Log '规则无变化，跳过缓存刷新与抽样。'
        Write-Log 'DNS 分域已生效：国内域名走国内解析器，其余交给 Tailscale（经 exit node）。回滚：tailnetsplit.ps1 dns-restore'
        return
    }

    Clear-DnsClientCache

    # 4) 抽样：国内解析器可用 + 域名能解析出地址（-QuickTimeout 避免在冷缓存上等十几秒）
    if (Test-DnsUdp -Server $domDns -Name 'www.baidu.com' -TimeoutMs 1500) {
        $ip = @(Resolve-DnsName 'www.baidu.com' -Type A -QuickTimeout -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress } | Select-Object -First 2 -ExpandProperty IPAddress)
        if ($ip.Count -gt 0) {
            Write-Log ("国内域名抽样：www.baidu.com -> {0}" -f ($ip -join ', '))
        } else {
            Write-Log '国内域名抽样：www.baidu.com 暂未返回结果（缓存正在重建，不影响规则生效）。' 'WARN'
        }
    } else {
        Write-Log ("国内 DNS {0} 没有应答，检查网络或换一个 -DnsServers。" -f $domDns) 'WARN'
    }

    Write-Log 'DNS 分域已生效：国内域名走国内解析器，其余交给 Tailscale（经 exit node）。回滚：tailnetsplit.ps1 dns-restore'
}

function Invoke-DnsRestore {
    $magicRule = 'TailnetSplit-MagicDNS'
    $cnRules = @(Get-DnsClientNrptRule -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like ($script:CnRulePrefix + '*') })

    # 这个函数全是写操作，DryRun 必须在最前面拦住。
    if ($DryRun) {
        Write-Log ("[dry-run] 删除 {0} 条国内域名 NRPT 规则（{1}*）" -f $cnRules.Count, $script:CnRulePrefix)
        Write-Log ("[dry-run] 删除 {0}（旧版遗留，如存在）" -f $magicRule)
        if (Test-Path -LiteralPath $script:DnsBackupFile) {
            $bkDry = $null
            try { $bkDry = Get-Content -LiteralPath $script:DnsBackupFile -Raw -Encoding utf8 | ConvertFrom-Json } catch { }
            if ($bkDry) {
                $addrsDry = @($bkDry.serverAddresses | Where-Object { $_ })
                if ($addrsDry.Count -gt 0) {
                    Write-Log ('[dry-run] 检测到旧版备份，网卡 DNS 将还原为：' + ($addrsDry -join ', '))
                } else {
                    Write-Log '[dry-run] 检测到旧版备份，网卡 DNS 将重置为 DHCP'
                }
                $corpDry = if ($null -ne $bkDry.corpDns) { [bool]$bkDry.corpDns } else { $true }
                Write-Log ("[dry-run] tailscale set --accept-dns={0}" -f $(if ($corpDry) { 'true' } else { 'false' }))
            }
        } else {
            Write-Log '[dry-run] 无旧版备份：网卡 DNS 与 accept-dns 不动'
        }
        Write-Log '[dry-run] 清空 DNS 缓存'
        return
    }

    # 1) 删国内域名白名单：删掉后这些域名也回到 Tailscale catch-all（经 exit node）
    if ($cnRules.Count -gt 0) {
        $cnRules | Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue
        Write-Log ("已删除 {0} 条国内域名 NRPT 规则。" -f $cnRules.Count)
    }

    # 2) 删旧版 MagicDNS 规则（旧方案关掉 accept-dns 才需要，新方案由 Tailscale 自己兜）
    Get-DnsClientNrptRule -ErrorAction SilentlyContinue | Where-Object DisplayName -eq $magicRule |
        Remove-DnsClientNrptRule -Force -ErrorAction SilentlyContinue

    # 3) 兼容旧版：如果还有 dns-backup.json，说明是旧版全局切 DNS 留下的，按备份还原一次
    $bk = $null
    if (Test-Path -LiteralPath $script:DnsBackupFile) {
        try { $bk = Get-Content -LiteralPath $script:DnsBackupFile -Raw -Encoding utf8 | ConvertFrom-Json } catch { }
    }
    if ($bk) {
        $addrs = @($bk.serverAddresses | Where-Object { $_ })
        if ($addrs.Count -gt 0) {
            Set-DnsClientServerAddress -InterfaceIndex ([int]$bk.ifIndex) -ServerAddresses $addrs
            Write-Log ("旧版备份：网卡 DNS 已还原为 {0}" -f ($addrs -join ', '))
        } else {
            Set-DnsClientServerAddress -InterfaceIndex ([int]$bk.ifIndex) -ResetServerAddresses
            Write-Log '旧版备份：原本是 DHCP，已重置为 DHCP。'
        }
        $corp = if ($null -ne $bk.corpDns) { [bool]$bk.corpDns } else { $true }
        $flag = if ($corp) { 'true' } else { 'false' }
        & tailscale set --accept-dns=$flag | Out-Null
        Remove-Item -LiteralPath $script:DnsBackupFile -Force -ErrorAction SilentlyContinue
        Write-Log ("旧版备份：accept-dns={0}" -f $flag)
    }

    Clear-DnsClientCache
    Write-Log 'DNS 已恢复：国内域名不再单独走国内解析器，全部交给 Tailscale（经 exit node）。'
}

function Invoke-Setup {
    <# 一条命令走完分流配置，替用户记住顺序。
       先做前提检查，再写路由。
       DNS 分域默认不做：国内域名照常交给 Tailscale 的 catch-all（多数会解析到海外边缘），
       避免把一批后缀绑死在 223.5.5.5 这个单点上（它不可达时单次查询要 16.6 秒且不回退）。
       需要国内解析时显式跑 dns-domestic。
       apply 内部已能在被 killswitch 拦住时自动解锁，所以不必显式先 unlock。 #>
    $ts = Get-TailscaleState
    if (-not $ts.Running) {
        # Tailscale 没跑时还继续，就会把网卡 DNS 改掉、NRPT 写进去，用户却在修 Tailscale。
        Write-Log 'Tailscale 没有在运行，或读不到它的状态；setup 已中止（未改动任何配置）。' 'ERROR'
        Write-Log '  先确认：tailscale status；服务没起就 Start-Service Tailscale。' 'ERROR'
        throw 'Tailscale 未运行，setup 已中止。'
    }
    if (-not $ts.ExitNodeOn) {
        Write-Log '当前没有启用 exit node，分流没有意义（国内本来就走本地）。' 'ERROR'
        Write-Log '  先 tailscale up --exit-node=<节点>，再跑 setup。' 'ERROR'
        throw '没有启用 exit node，setup 已中止（未改动任何配置）。'
    }

    if ($DryRun) {
        Write-Log '[dry-run] 将执行 apply（写 6115 条国内路由；killswitch 在拦会先自动解锁）'
        Write-Log '[dry-run] DNS 不做分域：国内域名会解析到海外边缘（默认取舍；需要时显式跑 dns-domestic）'
        return
    }

    Write-Log '=== setup：写路由（killswitch 会自动处理；DNS 分域默认不做）==='
    Invoke-Apply

    Write-Log ''
    Write-Log '=== setup 完成 ==='
    Write-Log '下一步：verify 看两个方向的实际公网 IP；要开机自启再跑 task-install。'
}

# ---------------------------------------------------------------- 帮助

function Show-Help {
    <# 面向第一次用的人：先给最常用三条，再按用途列全，最后是三个坑。
       刻意不用表格对齐 —— 中文在终端里宽度不定，空格对齐反而更乱。 #>
    $c = 'Cyan'; $w = 'White'; $g = 'Green'; $y = 'Yellow'

    Write-Host ''
    Write-Host '  tailnetsplit' -ForegroundColor $g
    Write-Host '  中国大陆目的地绕过 Tailscale exit node，其余流量继续走 exit node。' -ForegroundColor $w
    Write-Host ''

    Write-Host '  【最常用】' -ForegroundColor $c
    Write-Host '    setup            一条走完：前提检查 → 自动解锁 killswitch → 写国内路由（约 3 秒）' -ForegroundColor $w
    Write-Host '    verify           体检：两个方向的实际出口 IP、IPv6 默认路由归属，以及覆盖对账（我们写的路由内核是否真的在用）' -ForegroundColor $w
    Write-Host '    task-install     注册开机自启（SYSTEM 常驻 watch），之后不用手动跑任何命令' -ForegroundColor $w
    Write-Host ''

    Write-Host '  【日常】' -ForegroundColor $c
    Write-Host '    status           当前状态（默认动作）：出口节点 / 网卡 / 路由数 / 最近告警' -ForegroundColor $w
    Write-Host '    log -Lines 100   看日志尾部' -ForegroundColor $w
    Write-Host '    apply            只写路由（幂等；killswitch 在拦会自动解锁）' -ForegroundColor $w
    Write-Host '    remove           摘掉路由，回到基线' -ForegroundColor $w
    Write-Host '    off / on         暂停 / 恢复（暂停后 watch 空转，不写任何路由）' -ForegroundColor $w
    Write-Host '    ※ exit node 关掉时，本工具会把自己的国内路由自动摘掉，等 exit node 回来再写回；' -ForegroundColor DarkGray
    Write-Host '      要在 exit node 关闭期间照样铺路，用 apply -Force（这次会话内不会自动摘）。' -ForegroundColor DarkGray
    Write-Host '    panic            紧急：停 Tailscale 服务，瞬时回到未分流状态' -ForegroundColor $w
    Write-Host '    unlock / lock    手动结束 killswitch 子进程 / 重启 Tailscale 让它回来' -ForegroundColor $w
    Write-Host ''

    Write-Host '  【DNS 分域 · 可选，默认不做】' -ForegroundColor $c
    Write-Host '    dns-domestic     给 data\cn-domains.txt（133 条）加国内域名 NRPT → 223.5.5.5' -ForegroundColor $w
    Write-Host '                     ⚠ 单点风险：223.5.5.5 不可达时命中域名会卡 16.6 秒且不回退' -ForegroundColor $y
    Write-Host '                     写入前会先做 UDP 预检，不通直接拒绝，一条都不写' -ForegroundColor $w
    Write-Host '    dns-restore      删掉这些 NRPT 规则，回到全部交给 Tailscale' -ForegroundColor $w
    Write-Host ''

    Write-Host '  【计划任务】' -ForegroundColor $c
    Write-Host '    task-install     注册开机任务 TailnetSplit（锁定当前上行网卡；顺手换掉正在跑的旧 watch）' -ForegroundColor $w
    Write-Host '    task-remove      删除该任务' -ForegroundColor $w
    Write-Host '    ※ 任务以 SYSTEM 身份运行，普通权限下 Get-ScheduledTask / schtasks 查不到它，' -ForegroundColor DarkGray
    Write-Host '      这不是没装上。确认装没装用 status，或管理员终端看 taskschd.msc。' -ForegroundColor DarkGray
    Write-Host ''

    Write-Host '  【通用开关】' -ForegroundColor $c
    Write-Host '    -DryRun                 只打印计划，不改系统' -ForegroundColor $w
    Write-Host '    -Force                  明知 killswitch 在拦、或 exit node 关闭，也硬写路由（且不自动摘）' -ForegroundColor $w
    Write-Host '    -NoProbe                verify 时跳过发 HTTP 请求那一步' -ForegroundColor $w
    Write-Host '    -SampleN 200            verify 覆盖对账抽样条数（族间按清单比例分配，族内按掩码分层等距取）' -ForegroundColor $w
    Write-Host '    -Full                   verify 覆盖对账改全量核对（实测 6140 条约 1.7 秒）' -ForegroundColor $w
    Write-Host '    -Strict                 verify 发现覆盖冲突就返回非 0（默认只报告，不动既有脚本习惯）' -ForegroundColor $w
    Write-Host '    -IntervalSeconds 30     watch 轮询间隔（秒）' -ForegroundColor $w
    Write-Host '    -AutoUnlock             watch 发现被拦就自动解锁（task-install 自动带上）' -ForegroundColor $w
    Write-Host '    -UplinkAlias "以太网"  覆盖自动探测的上行网卡（一般不用填，task-install 会自动锁定；' -ForegroundColor $w
    Write-Host '                            锁定的网卡不可用时自动回退探测，日志会提示一次）' -ForegroundColor DarkGray
    Write-Host '    -DnsServers 223.5.5.5   换国内解析器（逗号分隔）' -ForegroundColor $w
    Write-Host '    -LegacyNetsh            路由读写退回 netsh（慢 10~30 倍，仅排查用）' -ForegroundColor $w
    Write-Host '    -IncludeWechat          并入微信/公众号补充网段（默认关闭；取舍记进 state.json）' -ForegroundColor $w
    Write-Host '                            -IncludeWechat:$false 显式关闭，并把已写入的补充路由摘掉' -ForegroundColor DarkGray
    Write-Host '                            清单是快照（微信会换 IP）：tools\update-wechat-extra.ps1 重新采样后再 apply' -ForegroundColor DarkGray
    Write-Host '    -IncludePhoneLink       并入 Phone Link（手机连接）的微软云端补充网段（默认关闭；取舍记进 state.json）' -ForegroundColor $w
    Write-Host '                            -IncludePhoneLink:$false 显式关闭，并把已写入的补充路由摘掉' -ForegroundColor DarkGray
    Write-Host '                            清单是快照（微软会换段）：tools\update-phonelink-extra.ps1 重新采样后再 apply' -ForegroundColor DarkGray
    Write-Host '                            两个开关互不干扰：关掉一个只摘自己那批段，不动另一个' -ForegroundColor DarkGray
    Write-Host '    -RestoreTailscale       off / panic 时顺带重启 Tailscale' -ForegroundColor $w
    Write-Host ''

    Write-Host '  【要知道的三件事】' -ForegroundColor $c
    Write-Host '    1. setup 不改 DNS。国内域名会解析到海外边缘、站点仍经 exit node —— 慢但能开。' -ForegroundColor $y
    Write-Host '    2. task-install 把脚本绝对路径写进任务，移动/重命名目录会让任务失效。' -ForegroundColor $y
    Write-Host '    3. 改系统状态的动作会自己提权（弹 UAC），不需要手动以管理员启动终端。' -ForegroundColor $y
    Write-Host ''
    Write-Host '  详细说明与实测数据见 README.md；单条命令的注释帮助：Get-Help .\tailnetsplit.ps1 -Full' -ForegroundColor $w
    Write-Host ''
}

# ---------------------------------------------------------------- 入口

switch ($Action) {
    'help'     { Show-Help }
    'status'   { Show-Status }
    'verify'   { Invoke-Verify }
    'log'      { Invoke-Log }
    'apply'    { Assert-Admin '写路由'; Invoke-Apply }
    'setup'    { Assert-Admin '配置分流'; Invoke-Setup }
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

# -Strict 只对 verify 有意义：默认不改退出码，这是「日常肉眼体检」这个定位的一部分。
# 放在 switch 之后统一退出，避免在函数里 exit（那样会跳过管道收尾）。
if ($script:ExitCode) { exit $script:ExitCode }
