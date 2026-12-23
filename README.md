# TailnetSplit

在 Windows 上开着 Tailscale exit node，但让**中国大陆目的地**走本地物理链路，其余流量继续走出口节点。

> **In English** — TailnetSplit keeps a Windows machine on a Tailscale exit node
> while sending mainland-China destinations over the local physical link.
>
> The non-obvious part: `wireguard-windows` installs a killswitch on the outbound
> adapter whenever an exit node is active, so writing routes alone is blocked.
> Either release that killswitch at run time, or patch Tailscale so it stops
> installing one — a route-only script fails for exactly this reason.
>
> The Chinese body below is the reference: commands, measured numbers and
> per-symptom fixes live there, with `docs/` for DNS, measurements, internals and
> troubleshooting.

> 所有结论都基于一台 Windows 11 测试机实测（Tailscale 1.106.6），实测方法和原始数据见 [docs/measurements.md](docs/measurements.md)。

## 前提

| 要求 | 说明 |
|---|---|
| Windows 10 / 11 | 路由写入与 WFP 接口都是 Windows 原生 API |
| Tailscale 已登录，且**已启用 exit node** | 没有 exit node 就没有分流的意义，`setup` 会直接拒绝执行 |
| 管理员权限 | 写路由表、结束 killswitch 子进程都需要。脚本会自己弹 UAC；点「是」之后新窗口跑完会自己关掉，**结果会回显在你当前这个终端里**（日志尾部 + `✓ 已完成` / `✗ 失败（退出码 N）`），不用再去别处确认 |
| PowerShell 5.1 及以上 | 系统自带的 `powershell.exe` 就行，不必装 PowerShell 7 |

还有一个不算前提但必须知道的事：exit node 开着时，wireguard-windows 会拉起 **killswitch**，按出站网卡拦截非隧道流量。**只加路由、不动 killswitch，一定失败**（`WSAEACCES 10013`）。

所以长期稳定需要两件事：Tailscale 侧打一个 1 行补丁（`patches/`，让 exit node 存在时不再装 killswitch），本脚本在 Windows 侧写国内路由。**只想先用起来的话，这两件都不用你操心**：`setup` 检测到被拦会自动解锁（等价于 `-Action unlock`），补丁只在「要开机长期稳定、不想每次都解锁」时才需要 —— 细节见后文「先给结论」。

## 三分钟上手

```powershell
git clone https://github.com/ricogli/tailnetsplit
cd tailnetsplit

# 一条走完：检查 → 自动解锁 killswitch → 写 6115 条国内路由
pwsh -File .\tailnetsplit.ps1 setup

# 确认两个方向真的分开了
pwsh -File .\tailnetsplit.ps1 verify

# 开机自启（之后不用再手动跑任何东西）
pwsh -File .\tailnetsplit.ps1 task-install
```

`setup` 内部按「前提检查 → 写路由」执行，任一步失败都会停下并说清原因。忘了命令跑 `help`；想看它打算做什么，先加 `-DryRun`：

```
pwsh -File .\tailnetsplit.ps1 setup -DryRun
```

### 如果你想一步步来

顺序也不会踩坑 —— `apply` 检测到 killswitch **会自动解锁再继续**，不必先记着跑 `unlock`：

```
# 0）刷新国内清单（可选，仓库默认已带快照）
pwsh -File .\tools\update-cn-list.ps1

# 1）看现状（不需要管理员）
pwsh -File .\tailnetsplit.ps1 status
pwsh -File .\tailnetsplit.ps1 verify

# 2）写路由。killswitch 在拦？脚本自己会解开，不用你先 unlock
pwsh -File .\tailnetsplit.ps1 apply

# 3）开机常驻（任务带 -AutoUnlock，重启后自己恢复）
pwsh -File .\tailnetsplit.ps1 task-install

# 可选、有单点风险：把国内域名解析回国内 IP（详见 [docs/dns.md](docs/dns.md)，默认不做）
# pwsh -File .\tailnetsplit.ps1 dns-domestic
```

### 三个防呆（都是实测过的）

| 你可能犯的错 | 现在会怎样 |
| --- | --- |
| 忘了 unlock，直接 `apply` | 自动解锁后继续写，不报错。日志里有一行 `检测到 killswitch 拦截…自动解锁后再写路由` |
| 只写路由、没做 DNS 分域 | 默认就是这个状态：`apply` 会提示国内域名解析到海外边缘（主动取舍，不是故障） |
| 没开 exit node 就跑 `apply`，或者关着分流就把 exit node 关了 | 自动把本工具写进去的国内路由摘掉（`PAUSED` 手动停用时另当别论，它优先且不被改写），exit node 回来再自动写回；`status` 会显示一行「暂停原因：exit node 未启用…」。确实要在 exit node 关闭期间铺路，用 `apply -Force` |

## 怎么确认生效

`verify` 会分别从「走本地」和「走 exit node」两个方向请求公网 IP，两个不同才算成功：

```
国内出口 : 203.0.113.45      ← 你的家宽
海外出口 : 198.51.100.7      ← exit node
判定     : 分流生效
```

`setup` 完成后 `verify` 的期望输出（节选）：

```
== 1. 路由命中 ==
  223.5.5.5         国内    以太网 (if 17)         192.0.2.1            ← 绿灯
  1.1.1.1           海外    Tailscale (if 47)       100.100.100.100     ← 绿灯

== 2. 实测出口 ==
  国内       https://myip.ipip.net     203.0.113.45    312 ms          ← 家宽的公网 IP
  海外       https://api.ipify.org     198.51.100.7    1040 ms         ← exit node 的公网 IP

== 5. 覆盖对账（内核最终会选哪条路由）==
  抽样 200 条（v4 140 / v6 60；补充段 24 条全量（微信 22 / Phone Link 2））
  结果：核对 200 条，命中物理网卡 200，被别的规则抢走 0（82 ms）
        补充段 24 条，命中物理网卡 24，被抢走 0（不计入上面的主段覆盖率）

== 6. 结论 ==
  判定    ✅ 国内走本地家宽、海外走 exit node，两条路径确实分开
  覆盖    核对 200 条，全部命中物理网卡；补充段 24 条，0 条被抢
```

第 2 段会真发两个 HTTP 请求，约 2～6 秒；只想快速看路由时用 `verify -NoProbe`。

这两个探针一律走 IPv4（自己开 socket 绑 IPv4，再按原域名做 SNI 与证书校验），并发起请求的对端按「先只有 A 记录的、后双栈的」排序 —— 双栈机器上 `HttpClient` 会优先 AAAA，而回显服务多为双栈，那样返回的是 IPv6，判「exit node 有没有接管 IPv4 默认路由」就全错了。代价是：**IPv6 方向的出口不在这个体检范围内**（本工具也不碰 IPv6 默认路由）。每个端点的失败原因都会逐条列出，不只是最后一个。

第 5 段「覆盖对账」问的和前几段不是一件事：前面看「表里有没有这条」，它问「内核给这个目的地选的到底是不是这条」。更具体的 TUN / VPN 规则会把我们的条目盖掉，而路由计数仍然是满的 —— 这就是「数字全绿、流量却没走对」的来源。默认抽样 200 条（族间按清单条数分配、族内按掩码长度排序后等距取，同一参数下可复现）；`-Full` 全量（6140 条约 1.7 秒）；`-Strict` 时发现冲突返回非 0，不带则只报告。补充段（微信系 / Phone Link）不参与抽样而是全量核对，且**单独计数**：它们的条数比主清单小一个量级，混进主段分母会把主段覆盖率算偏，也让人分不清「国家级清单漏了」与「某 App 的快照过期了」。

这一段的判据有个前提：**exit node 接管了默认路由**。所以 exit node 关着（或 `state` 记着 `pausedByExitNode`）时它会直接跳过并说明原因：那时内核本来就走物理网卡，路由不在本工具写入的表中，核对结果恒为「全部命中」，不具备判别力。

**「路由写对了」和「真的能用」是两件事**，实测过三种状态：

| 现象 | 含义 |
| --- | --- |
| 路由 `4288/4288` 全绿，但两个方向出口 IP 相同 | 国内域名被解析到海外边缘，请求实际走了 exit node。默认不分域时这是正常现象；要国内解析就显式跑 `dns-domestic` |
| 路由全绿、物理链路自检 `ok`、国内 IP 是家宽 | 这才是配置成功的状态 |
| 路由一条没写、日志说「exit node 已关闭：摘除本工具的国内路由」 | 这是正常的自动摘除：没开 exit node 时国内本来就走本地，留着 6k 条只是污染路由表。开回 exit node 后 `watch` 会自动写回（也可手动 `apply`） |

两个 IP 相同，说明国内路由没命中，回到 [docs/troubleshooting.md](docs/troubleshooting.md) 逐项排查。

***

## 出问题怎么还原

| 命令 | 作用 | 快慢 |
|---|---|---|
| `off` | 摘掉全部国内路由，watch 转为空转 | 秒级 |
| `panic` | 停 Tailscale 服务，瞬时回到全网直连 | 1 秒 |

## 日常注意事项

- **DNS 默认不分域**：国内域名会解析到海外边缘（例如 baidu → `103.235.46.96`），站点仍经 exit node 访问，慢但能开。可选 `dns-domestic`，代价是 `223.5.5.5` 不可达时单次查询卡 16.6 秒且不回退。
- **清单是快照**：`data/cn-v4.txt` / `cn-v6.txt` 是某个时间点的 CIDR 快照，国内新分配的网段不会自己进来，需要用 `tools/update-cn-list.ps1` 重新生成。
- **微信系补充网段默认不启用**：`data/wechat-extra-v4.txt` / `-v6.txt` 由 `tools/update-wechat-extra.ps1` 采样生成，属于可选扩展，`setup -IncludeWechat`（或 `apply -IncludeWechat`）才并入。它同样是快照，微信换 IP 后会漏，`verify` 里「走 Tailscale」重新冒出来就重跑生成器再 `apply`（见下文「可选扩展：补充网段（微信系 / Phone Link）」）。
- **Phone Link（手机连接）补充网段默认不启用**：开着 exit node 时，Phone Link 的 `CrossDeviceService` 走的是微软云端（Azure 的 `20.x` / `13.x` 段），**不是手机所在的局域网** —— 所以手机与电脑在同一个 Wi-Fi 下，它照样可能显示 `Disconnected`（手机端 App Split Tunneling 排除 `Link to Windows` 也不管用，被绕的不是局域网流量）。要拉直：`setup -IncludePhoneLink`，清单来自 `tools/update-phonelink-extra.ps1`；这两段是微软 / Azure 公共网段，同段里可能还有别的微软服务，所以只做默认关闭的显式开关，永不并入 `cn-v4`。
- **重启后需要自愈**：没打补丁的机器上，重启会让 killswitch 跟着 exit node 回来，所以 `task-install` 注册的 watch 默认带 `-AutoUnlock`。
- **`task-install` 会锁定当前上行网卡**：多网卡机器上防止 SYSTEM 环境挑到没插线的那块。锁定的网卡一旦不可用（笔记本从酒店 Wi-Fi 换到公司有线、或手动关了 Wi-Fi），`watch` 会自动回退探测别的网卡并提示一次，换回来也会自动切回 —— 不必急着重装任务。
- **换 Wi-Fi / 换酒店要跑一次 `apply`**：路由是「前缀 + 物理网关」绑死的，网关一变（甚至只是同一网卡换网段）旧路由就失效。`watch` 会自动收拾；`status` 出现「N 条存在但下一跳过期」就是这个信号。换了脚本文件之后要让它生效，**重跑一次 `task-install` 就行**（它会结束旧 `watch` 进程再由任务拉起新的；只改文件不重装的话，内存里那个进程还是旧代码，直到重启机器）。
- **关掉 exit node 会自动摘路由**：没开 exit node 时国内本来就走本地，本工具会把自己写进去的那 6k 条摘掉（`apply` 立即，`watch` 一轮内），`status` 显示「暂停原因」，exit node 回来再自动写回。这是唯一会主动删系统路由的状态，认领判据是「前缀 + (网卡, 下一跳)」，代价与边界见 [docs/internals.md](docs/internals.md) 的固有边界第 6 条。

> 机制层面的固有边界（补丁会被 Tailscale 升级覆盖、物理链路没有 IPv6 时国内 v6 仍走 exit node、killswitch 关掉后不再防泄漏、`verify` 出口探针只测 IPv4）见 [docs/internals.md](docs/internals.md) 的「固有边界」。

> **深入阅读**：命令、验证与还原留在本文；其余按需跳转 —— DNS 为什么默认不做 → [docs/dns.md](docs/dns.md)；排错手册 → [docs/troubleshooting.md](docs/troubleshooting.md)；实测数据与性能 → [docs/measurements.md](docs/measurements.md)；实现细节与固有边界 → [docs/internals.md](docs/internals.md)；架构选型 → [docs/architecture-options.md](docs/architecture-options.md)。

***

## 先给结论



1. **是，exit node 默认吃全部流量**：启用后 Tailscale 在路由表里写入

   `0.0.0.0/0`（IPv4）和 `::/0`（IPv6），下一跳 `100.100.100.100`、走 Tailscale 虚拟网卡；

   DNS 也被接管（`100.100.100.100` → 经出口节点解析）。

2. **但「只加一条更具体的国内路由」在这台机器上不成立** —— Tailscale 在启用 exit node 时会同时拉起

   wireguard-windows 的 **killswitch**（WFP 层过滤器：只允许隧道接口 + 回环 + 局域网 + 53 端口出站）。

   更具体的路由确实能命中物理网卡，但包会在 ALE\_AUTH\_CONNECT 层被丢掉。

   本机实测（exit node = `exit-node`，物理上行 = 以太网 / 192.0.2.146 /gw 192.0.2.1）：



| 动作（绑定物理源地址 192.0.2.146）     | 结果                  | 说明                                                                          |
| --------------------------- | ------------------- | --------------------------------------------------------------------------- |
| → 223.5.5.5:53              | **OK，31ms**         | 物理链路本身完全可用（走隧道要 294ms）                                                      |
| → 114.114.114.114:53        | **OK，39ms**         | 同上                                                                          |
| → 223.5.5.5:443             | **WSAEACCES 10013** | 被 killswitch 拦，`An attempt was made to access a socket in a way forbidden…` |
| → 223.5.5.5:80              | **WSAEACCES**       | 不止 443                                                                      |
| → 1.1.1.1:443 / 8.8.8.8:443 | **WSAEACCES**       | 海外目标一样被拦                                                                    |

→ 结论：**53 放行、其它端口一律拦，且与目的地无关** —— 拦截是挂在「出站网卡」上的。

所以纯路由脚本一定失败，必须先解决 killswitch。



**完整方案 = 两件东西**：

* **① Tailscale 侧**：一个 1 行的补丁，让 exit node 存在时不再装 killswitch（`patches/`）。

* **② Windows 侧**：把国内 CIDR 以「更具体前缀 + 物理网关」写进路由表，并在网络变化时自动重算（本仓库主脚本）。

* 不想重新编译 Tailscale？`-Action unlock` 可以临时结束 killswitch 子进程（重启 / 重连后失效，适合先验证）。



***

## 数据流



```
                    ┌──────────────────────────── 目的地 ────────────────────────────┐
                    │                                                                │
 应用 ──► Windows 路由表（最长前缀匹配）                                                  │
                    │                                                                │
        ┌───────────┴────────────┐                                                   │
        │ 命中 data/cn-v4|v6.txt │                                                   │
        │ （4288 + 1827 条前缀）  │                                                   │
        ▼                        ▼                                                   │
  以太网 / 192.0.2.1      Tailscale 网卡 / 100.100.100.100 ──► exit node ──► Internet ─┘
  （国内直连，不绕路）      （海外流量，保持出口语义）
```

补丁只做一件事：exit node 存在时**不装** killswitch，让上面这条「物理网卡分支」的包能真正发出去。



***

## 命令一览



| 命令                             | 需要管理员 | 作用                                                          |
| ------------------------------ | ----- | ----------------------------------------------------------- |
| `help`                         | 否     | 用法总览：最常用三条、按用途分组的全部命令、通用开关、三个必须知道的坑                     |
| `status`                       | 否     | 出口节点 / 上行网卡 / killswitch / 已写路由数 / watch 心跳 / 暂停原因 / 清单时间 / 最近 3 条告警；两份补充网段（微信系 / Phone Link）各占独立一行 |
| `verify`                       | 否     | 五段式体检：内核会把每个目的地送到哪块网卡 → 两个方向实测出口公网 IP → 物理链路自检 → 一致性判定 → 覆盖对账（内核最终选的是不是我们写的那条）；结论行另附 IPv6 默认路由归属 |
| `verify -NoProbe`              | 否     | 同上，但跳过发请求那一步，只看路由命中（快）                                      |
| `log`                          | 否     | 看日志尾部，WARN/ERROR 上色（`-Lines 120` 控制行数）                      |
| `setup`                        | 是     | 一条走完：前提检查 → 写路由（killswitch 自动处理、自动解锁）。DNS 分域默认不做 |
| `apply`                        | 是     | 按差量写入国内路由（`store=active`，不污染持久路由表）。检测到 killswitch 会先自动解锁再写；exit node 关着则改为「摘除本工具的路由」（`-Force` 可强制铺路） |
| `on`                           | 是     | 总开关置 on：清掉 `PAUSED` 标记并写入路由                                 |
| `off`                          | 是     | 总开关置 off：写 `PAUSED` 标记 + 摘除全部国内路由（watch 之后空转，不会偷偷写回）        |
| `panic`                        | 是     | 紧急还原：先停 Tailscale 服务（瞬时回到全网直连），再清路由。见 [docs/troubleshooting.md](docs/troubleshooting.md)                   |
| `remove`                       | 是     | 摘掉本工具写入的路由                                                  |
| `watch`                        | 是     | 常驻：网卡 / 网关 /exit node / 清单变化时自动重算（`-IntervalSeconds` 默认 30）；exit node 关掉时自动摘除本工具的路由 |
| `unlock`                       | 是     | 结束 `tailscaled.exe /firewall` 子进程，临时关掉 killswitch，并自检是否成功   |
| `lock`                         | 是     | 重启 Tailscale 服务，恢复 killswitch                               |
| `dns-domestic`                 | 是     | ⚠ 可选：按 `data/cn-domains.txt` 给国内域名后缀加 NRPT（走国内解析器）。写入前预检 `223.5.5.5`，不通即拒绝。**有单点风险，见 [docs/dns.md](docs/dns.md)** |
| `dns-restore`                  | 是     | 删掉这些 NRPT 规则，回到全部走 Tailscale。网卡 DNS 与 `accept-dns` 全程不动 |
| `task-install` / `task-remove` | 是     | 注册 / 删除开机自启的计划任务 `TailnetSplit`（SYSTEM 身份跑 `watch`，带 `-AutoUnlock`，并自动锁定当前上行网卡）         |

> **`Get-ScheduledTask` 查不到 `TailnetSplit` ≠ 没装上。** 该任务以 SYSTEM 身份运行，任务计划程序给它的安全描述符只包含 SYSTEM 与 Administrators；普通权限下 `Get-ScheduledTask` 返回空、`schtasks /query` 直接 `Access is denied`。用 `schtasks /create /ru SYSTEM` 建的对照任务表现完全一样，属系统既有行为。确认装没装看 `status`（判据是 `C:\Windows\System32\Tasks\TailnetSplit` 是否落盘），或在管理员终端打开 `taskschd.msc`。

通用开关：`-DryRun`（只打印计划）、`-Force`（明知 killswitch 还在、或 exit node 关着，也硬写路由；这样写进去的路由不会被自动摘）、`-AutoUnlock`（watch 期间发现被拦就自动解锁）、`-IncludeWechat`（**可选**：把 `data/wechat-extra-*.txt` 的微信/公众号补充网段并入清单，默认不启用）、`-IncludePhoneLink`（**可选**：把 `data/phonelink-extra-*.txt` 的 Phone Link 微软云端补充网段并入清单，默认不启用；两个开关互不干扰，关掉一个只摘自己那批）、`-UplinkAlias '以太网'`（覆盖自动探测的网卡；`task-install` 会自动锁定当前上行，一般不用填）、`-DnsServers 223.5.5.5,119.29.29.29`（换解析器）、`-LegacyNetsh`（路由读写退回 `netsh -f`，只在排查疑难或 API 加载失败时用，慢 10\~30 倍）、`-SampleN 200` / `-Full` / `-Strict`（只作用于 `verify` 的覆盖对账：抽样条数 / 全量核对 / 有冲突时返回非 0）。

Runner 用 `pwsh` 或 `powershell` 都行，脚本按 **Windows PowerShell 5.1** 写（`#Requires -Version 5.1`），不需要装 PowerShell 7。路由读写用的 C# 源码在 `lib\TsRouteApi.cs`，首次运行会编译一次（约 2.6 秒）并把 DLL 缓存在 `state\`，之后每次加载只要几十毫秒。

日志：`state\tailnetsplit.log`。



***

## 可选扩展：补充网段（微信系 / Phone Link）—— 那是路由问题，不是 DNS 问题

> **默认关闭。** 这里描述的两份补充网段（`data/wechat-extra-v4.txt` / `-v6.txt` 与 `data/phonelink-extra-v4.txt` / `-v6.txt`）
> 都属于**可选扩展**：本工具的主体是「国家级 CN 段」分流，这两份是针对某个 App 的解析 / 连接快照，会过期、也带个人取舍，
> 所以不再无条件塞进主清单。要启用：`setup -IncludeWechat` / `setup -IncludePhoneLink`（`apply -IncludeWechat` /
> `apply -IncludePhoneLink` 同样有效，区别只是前者还会顺带做前提检查）；关闭：加 `:$false`（关闭时会把已写入的补充路由一并摘掉）。
> 两个开关**各自独立**：关掉其中一个只摘自己那批段，不动另一个。
> 开关分别记在 `state.json` 的 `includeWechat` / `includePhoneLink` 里，
> 之后 `setup` / `apply` / `watch` 不带开关就沿用上次的选择；`task-install` 刻意**不**把开关写进
> 任务参数（两处都记就成了两个真相源，任务里写着 `-IncludeWechat` 的话，之后 `apply -IncludeWechat:$false`
> 也压不住 —— watch 每轮按参数走，重启后又拉回开启）。所以切完开关下一个巡检周期就生效，不必重装任务。
> 未启用时 `verify` 的专项断言小节只提示「未启用」，不报红字；`status` 里两份补充网段各占独立一行。
> 数据文件与生成器 `tools/update-wechat-extra.ps1` / `tools/update-phonelink-extra.ps1` 都保留，随时可重跑刷新。

### 微信系

`data/wechat-extra-*.txt` 收的是微信 / 公众号域名实际解析到、但没被 `cn-v4` / `cn-v6` 覆盖的网段。判据是进程真实连接，
不是 DNS 答案：微信自带 HTTPDNS、会缓存 IP。清单过期后 `verify` 会把「走 Tailscale」的对端点名出来，重跑生成器再 `apply`。

### Phone Link（手机连接）

Windows「手机连接」的 `CrossDeviceService` **不连手机所在的局域网**，它连的是微软云端（实测对端落在 `20.189.170.0/24`、
`13.107.6.0/24`）。开着 exit node 时这些连接整条走 Tailscale 虚拟网卡，于是手机与电脑在同一个 Wi-Fi 下，Phone Link 仍显示
`Disconnected`；手机端把 `Link to Windows` 排除出 Tailscale 隧道也无效 —— 被绕的不是局域网流量。

所以这一项和微信系同构：`tools/update-phonelink-extra.ps1` 采样 `PhoneExperienceHost` / `CrossDeviceService` /
`YourPhoneAppProxyHost` 的活跃 TCP 连接，把对端收成 `/24`（IPv6 取 `/32`），默认增量合并（`-Replace` 才全量重采），
`setup -IncludePhoneLink` 才并入。这两段属微软 / Azure 公共网段，同段里可能还有别的微软服务，因此**永不并入主清单**；
`verify` 在启用时按真实连接核对是否走物理网卡，未启用只打灰字提示。微软换段后会漏，症状同样是 `verify` 里点名「走 Tailscale」，
重跑生成器、确认新段后再 `apply`。

***

## 目录



```
tailnetsplit.ps1                 主脚本（status/apply/remove/watch/verify/unlock/lock/dns-*/task-*）
lib\TsRouteApi.cs                路由读写：IP Helper API v2 的 P/Invoke 封装（写/删/整表快照/查最优路由）
tools\update-cn-list.ps1         刷新并压缩国内 CIDR（无第三方依赖，IPv4/IPv6 共用 BigInteger 实现）
tools\update-wechat-extra.ps1    生成微信系补充网段（可选扩展，-IncludeWechat 才并入）
tools\update-phonelink-extra.ps1 采样 Phone Link 的活跃连接生成补充网段（可选扩展，-IncludePhoneLink 才并入）
tools\aggregate-analysis.ps1     清单合并可行性分析（只读；结论见 docs/measurements.md 4.3）
data\cn-v4.txt                   4288 条（IPv4）
data\cn-v6.txt                   1827 条（IPv6）
data\cn-domains.txt              133 条国内域名后缀（仅在手动 dns-domestic 时使用）
data\wechat-domains.txt          微信系域名清单（生成补充网段与 verify 断言共用同一份）
data\wechat-extra-v4.txt         微信系补充网段，IPv4（另有 -v6，默认不并入）
data\phonelink-extra-v4.txt      Phone Link 补充网段，IPv4（另有 -v6 空模板，默认不并入）
data\meta.json                   清单来源 / 生成时间 / 条数
patches\*.patch                  Tailscale 补丁（关 killswitch）
state\                           运行状态、日志、编译产物（已在 .gitignore）
```

`data\` 的两个 CIDR 清单（约 105KB）和 `cn-domains.txt` 都随仓库走，克隆下来直接能 `apply`，不必先联网拉清单；CIDR 想更新就 `tools\update-cn-list.ps1`，域名清单直接编辑 `data\cn-domains.txt` 后重跑 `dns-domestic`（仅在启用分域时）。

三条入库约定（都是为了保证别人 clone 下来就能用）：

1. `.gitattributes` 写 `* text=auto eol=lf`，**强制 LF 入库**。原因是 `patches\*.patch` 一旦被 CRLF 污染，在别人的 Linux/macOS 或 WSL 上 `git apply` 就有概率失败；`.ps1` 用 LF 对 PowerShell 5.1 和 7 都没有影响（已实测）。

2. `state\`（运行状态、日志、`PAUSED` 标记）与 `*.log` 在 `.gitignore` 里，不入库 —— 里面的网卡名 / IP 是本机私货。

3. 仓库里的内网地址是**脱敏后的占位值**：网段用 RFC 5737 文档地址（`192.0.2.0/24`）、tailnet 用 `example-tailnet.ts.net`、出口节点用 `exit-node`。照着数字抄不会通，但结论和判断依据不受影响。`verify` 里的出口节点 IP 是运行时从 `tailscale status --json` 取的，代码里没有写死。

许可证：MIT（见 `LICENSE`）。