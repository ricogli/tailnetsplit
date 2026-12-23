# TailnetSplit

在 Windows 上开着 Tailscale exit node，但让**中国大陆目的地**走本地物理链路，其余流量继续走出口节点。

> 所有结论都基于一台 Windows 11 测试机实测（Tailscale 1.106.6），实测方法和原始数据见「十、实测记录」。

## 前提

| 要求 | 说明 |
|---|---|
| Windows 10 / 11 | 路由写入与 WFP 接口都是 Windows 原生 API |
| Tailscale 已登录，且**已启用 exit node** | 没有 exit node 就没有分流的意义，`setup` 会直接拒绝执行 |
| 管理员权限 | 写路由表、结束 killswitch 子进程都需要。脚本会自己弹 UAC；点「是」之后新窗口跑完会自己关掉，**结果会回显在你当前这个终端里**（日志尾部 + `✓ 已完成` / `✗ 失败（退出码 N）`），不用再去别处确认 |
| PowerShell 5.1 及以上 | 系统自带的 `powershell.exe` 就行，不必装 PowerShell 7 |

还有一个不算前提但必须知道的事：exit node 开着时，wireguard-windows 会拉起 **killswitch**，按出站网卡拦截非隧道流量。**只加路由、不动 killswitch，一定失败**（`WSAEACCES 10013`）。

所以完整方案是两件事：Tailscale 侧打一个 1 行补丁（`patches/`，让 exit node 存在时不再装 killswitch），本脚本在 Windows 侧写国内路由。**只想先用起来的话，这两件都不用你操心**：`setup` 检测到被拦会自动解锁（等价于 `-Action unlock`），补丁只在「要开机长期稳定、不想每次都解锁」时才需要 —— 细节在读完后文「二、怎么发现的」再看。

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

忘了命令跑 `help`；想先看它打算做什么，加 `-DryRun`。更细的步骤、三个防呆、可选的 DNS 分域，见「三、快速开始」。

## 怎么确认生效

`verify` 会分别从「走本地」和「走 exit node」两个方向请求公网 IP，两个不同才算成功：

```
国内出口 : 203.0.113.45      ← 你的家宽
海外出口 : 198.51.100.7      ← exit node
判定     : 分流生效
```

两个 IP 相同，说明国内路由没命中，回到「十二、观测与还原」逐项排查。

## 出问题怎么还原

| 命令 | 作用 | 快慢 |
|---|---|---|
| `off` | 摘掉全部国内路由，watch 转为空转 | 秒级 |
| `panic` | 停 Tailscale 服务，瞬时回到全网直连 | 1 秒 |

## 已知限制

- **DNS 默认不分域**：国内域名会解析到海外边缘（例如 baidu → `103.235.46.96`），站点仍经 exit node 访问，慢但能开。可选 `dns-domestic`，代价是 `223.5.5.5` 不可达时单次查询卡 16.6 秒且不回退。
- **清单是快照**：`data/cn-v4.txt` / `cn-v6.txt` 是某个时间点的 CIDR 快照，国内新分配的网段不会自己进来，需要用 `tools/update-cn-list.ps1` 重新生成。
- **微信系补充网段默认不启用**：`data/wechat-extra-v4.txt` / `-v6.txt` 由 `tools/update-wechat-extra.ps1` 采样生成，属于可选扩展，`setup -IncludeWechat`（或 `apply -IncludeWechat`）才并入。它同样是快照，微信换 IP 后会漏，`verify` 里「走 Tailscale」重新冒出来就重跑生成器再 `apply`（见 5.8 节）。
- **重启后需要自愈**：没打补丁的机器上，重启会让 killswitch 跟着 exit node 回来，所以 `task-install` 注册的 watch 默认带 `-AutoUnlock`。
- **`task-install` 会锁定当前上行网卡**：多网卡机器上防止 SYSTEM 环境挑到没插线的那块。锁定的网卡一旦不可用（笔记本从酒店 Wi-Fi 换到公司有线、或手动关了 Wi-Fi），`watch` 会自动回退探测别的网卡并提示一次，换回来也会自动切回 —— 不必急着重装任务。
- **换 Wi-Fi / 换酒店要跑一次 `apply`**：路由是「前缀 + 物理网关」绑死的，网关一变（甚至只是同一网卡换网段）旧路由就失效。`watch` 会自动收拾；`status` 出现「N 条存在但下一跳过期」就是这个信号。换了脚本文件之后要让它生效，**重跑一次 `task-install` 就行**（它会结束旧 `watch` 进程再由任务拉起新的；只改文件不重装的话，内存里那个进程还是旧代码，直到重启机器）。
- **关掉 exit node 会自动摘路由**：没开 exit node 时国内本来就走本地，本工具会把自己写进去的那 6k 条摘掉（`apply` 立即，`watch` 一轮内），`status` 显示「暂停原因」，exit node 回来再自动写回。这是唯一会主动删系统路由的状态，认领判据是「前缀 + (网卡, 下一跳)」，代价与边界见第九节第 6 条。

> **读法建议**：「一～四」是结论、数据流、上手、命令表；「五、DNS」解释为什么默认不做分域；「九～十一」是限制与实测证据；「十二」是排错与还原；「十五」是性能优化过程。只想用的话，前四节加十二节够了。

***

## 一、先给结论



1. **是，exit node 默认吃全部流量**：启用后 Tailscale 在路由表里写入

   `0.0.0.0/0`（IPv4）和 `::/0`（IPv6），下一跳 `100.100.100.100`、走 Tailscale 虚拟网卡；

   DNS 也被接管（`100.100.100.100` → 经出口节点解析）。

2. **但「只加一条更具体的国内路由」在这台机器上不成立** —— Tailscale 在启用 exit node 时会同时拉起

   wireguard-windows 的 **killswitch**（WFP 层过滤器：只允许隧道接口 + 回环 + 局域网 + 53 端口出站）。

   更具体的路由确实能命中物理网卡，但包会在 ALE\_AUTH\_CONNECT 层被丢掉。

   本机实测（exit node = `exit-node`，物理上行 = Wi-Fi 2 / 192.0.2.146 /gw 192.0.2.1）：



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

## 二、数据流



```
                    ┌──────────────────────────── 目的地 ────────────────────────────┐
                    │                                                                │
 应用 ──► Windows 路由表（最长前缀匹配）                                                  │
                    │                                                                │
        ┌───────────┴────────────┐                                                   │
        │ 命中 data/cn-v4|v6.txt │                                                   │
        │ （4288 + 1827 条前缀）  │                                                   │
        ▼                        ▼                                                   │
  Wi-Fi 2 / 192.0.2.1      Tailscale 网卡 / 100.100.100.100 ──► exit node ──► Internet ─┘
  （国内直连，不绕路）      （海外流量，保持出口语义）
```

补丁只做一件事：exit node 存在时**不装** killswitch，让上面这条「物理网卡分支」的包能真正发出去。



***

## 三、快速开始

**两条命令就能跑起来**（都可弹 UAC，不需要你记顺序）：

```
cd D:\github\tailnetsplit

# 一条走完：处理 killswitch → 写 6115 条路由（DNS 分域默认不做，见第五节）
pwsh -File .\tailnetsplit.ps1 setup

# 确认两个方向真的分开了
pwsh -File .\tailnetsplit.ps1 verify

# 可选：开机自启（之后就不用手动跑任何东西）
pwsh -File .\tailnetsplit.ps1 task-install
```

`setup` 内部按「前提检查 → 写路由」执行，任一步失败都会停下并说清原因。忘了命令就 `tailnetsplit.ps1 help`。想看它打算做什么，先加 `-DryRun`：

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

# 可选、有单点风险：把国内域名解析回国内 IP（详见第五节，默认不做）
# pwsh -File .\tailnetsplit.ps1 dns-domestic
```

### 三个防呆（都是实测过的）

| 你可能犯的错 | 现在会怎样 |
| --- | --- |
| 忘了 unlock，直接 `apply` | 自动解锁后继续写，不报错。日志里有一行 `检测到 killswitch 拦截…自动解锁后再写路由` |
| 只写路由、没做 DNS 分域 | 默认就是这个状态：`apply` 会提示国内域名解析到海外边缘（主动取舍，不是故障） |
| 没开 exit node 就跑 `apply`，或者关着分流就把 exit node 关了 | 自动把本工具写进去的国内路由摘掉（`PAUSED` 手动停用时另当别论，它优先且不被改写），exit node 回来再自动写回；`status` 会显示一行「暂停原因：exit node 未启用…」。确实要在 exit node 关闭期间铺路，用 `apply -Force` |

`setup` 完成后 `verify` 的期望输出（节选）：

```
== 1. 路由命中 ==
  223.5.5.5         国内    Wi-Fi 2 (if 17)         192.0.2.1            ← 绿灯
  1.1.1.1           海外    Tailscale (if 47)       100.100.100.100     ← 绿灯

== 2. 实测出口 ==
  国内       https://myip.ipip.net     203.0.113.45    312 ms          ← 家宽的公网 IP
  海外       https://api.ipify.org     198.51.100.7    1040 ms         ← exit node 的公网 IP

== 5. 覆盖对账（内核最终会选哪条路由）==
  抽样 200 条（v4 140 / v6 60；补充段 25 条全量）
  结果：核对 225 条，命中物理网卡 225，被别的规则抢走 0（82 ms）

== 6. 结论 ==
  判定    ✅ 国内走本地家宽、海外走 exit node，两条路径确实分开
  覆盖    核对 225 条，全部命中物理网卡
```

第 2 段会真发两个 HTTP 请求，约 2～6 秒；只想快速看路由时用 `verify -NoProbe`。

这两个探针一律走 IPv4（自己开 socket 绑 IPv4，再按原域名做 SNI 与证书校验），并发起请求的对端按「先只有 A 记录的、后双栈的」排序 —— 双栈机器上 `HttpClient` 会优先 AAAA，而回显服务多为双栈，那样返回的是 IPv6，判「exit node 有没有接管 IPv4 默认路由」就全错了。代价是：**IPv6 方向的出口不在这个体检范围内**（本工具也不碰 IPv6 默认路由）。每个端点的失败原因都会逐条列出，不只是最后一个。

第 5 段「覆盖对账」问的和前几段不是一件事：前面看「表里有没有这条」，它问「内核给这个目的地选的到底是不是这条」。更具体的 TUN / VPN 规则会把我们的条目盖掉，而路由计数仍然是满的 —— 这就是「数字全绿、流量却没走对」的来源。默认抽样 200 条（族间按清单条数分配、族内按掩码长度排序后等距取，同一参数下可复现）；`-Full` 全量（6140 条约 1.7 秒）；`-Strict` 时发现冲突返回非 0，不带则只报告。

这一段的判据有个前提：**exit node 接管了默认路由**。所以 exit node 关着（或 `state` 记着 `pausedByExitNode`）时它会直接跳过并说明原因：那时内核本来就走物理网卡，路由不在本工具写入的表中，核对结果恒为「全部命中」，不具备判别力。

**「路由写对了」和「真的能用」是两件事**，实测过三种状态：

| 现象 | 含义 |
| --- | --- |
| 路由 `4288/4288` 全绿，但两个方向出口 IP 相同 | 国内域名被解析到海外边缘，请求实际走了 exit node。默认不分域时这是正常现象；要国内解析就显式跑 `dns-domestic` |
| 路由全绿、物理链路自检 `ok`、国内 IP 是家宽 | 这才是配置成功的状态 |
| 路由一条没写、日志说「exit node 已关闭：摘除本工具的国内路由」 | 这是正常的自动摘除：没开 exit node 时国内本来就走本地，留着 6k 条只是污染路由表。开回 exit node 后 `watch` 会自动写回（也可手动 `apply`） |



***

## 四、命令一览



| 命令                             | 需要管理员 | 作用                                                          |
| ------------------------------ | ----- | ----------------------------------------------------------- |
| `help`                         | 否     | 用法总览：最常用三条、按用途分组的全部命令、通用开关、三个必须知道的坑                     |
| `status`                       | 否     | 出口节点 / 上行网卡 / killswitch / 已写路由数 / watch 心跳 / 暂停原因 / 清单时间 / 最近 3 条告警            |
| `verify`                       | 否     | 五段式体检：内核会把每个目的地送到哪块网卡 → 两个方向实测出口公网 IP → 物理链路自检 → 一致性判定 → 覆盖对账（内核最终选的是不是我们写的那条）；结论行另附 IPv6 默认路由归属 |
| `verify -NoProbe`              | 否     | 同上，但跳过发请求那一步，只看路由命中（快）                                      |
| `log`                          | 否     | 看日志尾部，WARN/ERROR 上色（`-Lines 120` 控制行数）                      |
| `setup`                        | 是     | 一条走完：前提检查 → 写路由（killswitch 自动处理、自动解锁）。DNS 分域默认不做 |
| `apply`                        | 是     | 按差量写入国内路由（`store=active`，不污染持久路由表）。检测到 killswitch 会先自动解锁再写；exit node 关着则改为「摘除本工具的路由」（`-Force` 可强制铺路） |
| `on`                           | 是     | 总开关置 on：清掉 `PAUSED` 标记并写入路由                                 |
| `off`                          | 是     | 总开关置 off：写 `PAUSED` 标记 + 摘除全部国内路由（watch 之后空转，不会偷偷写回）        |
| `panic`                        | 是     | 紧急还原：先停 Tailscale 服务（瞬时回到全网直连），再清路由。见第十二节                   |
| `remove`                       | 是     | 摘掉本工具写入的路由                                                  |
| `watch`                        | 是     | 常驻：网卡 / 网关 /exit node / 清单变化时自动重算（`-IntervalSeconds` 默认 30）；exit node 关掉时自动摘除本工具的路由 |
| `unlock`                       | 是     | 结束 `tailscaled.exe /firewall` 子进程，临时关掉 killswitch，并自检是否成功   |
| `lock`                         | 是     | 重启 Tailscale 服务，恢复 killswitch                               |
| `dns-domestic`                 | 是     | ⚠ 可选：按 `data/cn-domains.txt` 给国内域名后缀加 NRPT（走国内解析器）。写入前预检 `223.5.5.5`，不通即拒绝。**有单点风险，见第五节** |
| `dns-restore`                  | 是     | 删掉这些 NRPT 规则，回到全部走 Tailscale。网卡 DNS 与 `accept-dns` 全程不动 |
| `task-install` / `task-remove` | 是     | 注册 / 删除开机自启的计划任务 `TailnetSplit`（SYSTEM 身份跑 `watch`，带 `-AutoUnlock`，并自动锁定当前上行网卡）         |

> **`Get-ScheduledTask` 查不到 `TailnetSplit` ≠ 没装上。** 该任务以 SYSTEM 身份运行，任务计划程序给它的安全描述符只包含 SYSTEM 与 Administrators；普通权限下 `Get-ScheduledTask` 返回空、`schtasks /query` 直接 `Access is denied`。用 `schtasks /create /ru SYSTEM` 建的对照任务表现完全一样，属系统既有行为。确认装没装看 `status`（判据是 `C:\Windows\System32\Tasks\TailnetSplit` 是否落盘），或在管理员终端打开 `taskschd.msc`。

通用开关：`-DryRun`（只打印计划）、`-Force`（明知 killswitch 还在、或 exit node 关着，也硬写路由；这样写进去的路由不会被自动摘）、`-AutoUnlock`（watch 期间发现被拦就自动解锁）、`-IncludeWechat`（**可选**：把 `data/wechat-extra-*.txt` 的微信/公众号补充网段并入清单，默认不启用，见 5.8 节）、`-UplinkAlias '以太网'`（覆盖自动探测的网卡；`task-install` 会自动锁定当前上行，一般不用填）、`-DnsServers 223.5.5.5,119.29.29.29`（换解析器）、`-LegacyNetsh`（路由读写退回 `netsh -f`，只在排查疑难或 API 加载失败时用，慢 10\~30 倍）、`-SampleN 200` / `-Full` / `-Strict`（只作用于 `verify` 的覆盖对账：抽样条数 / 全量核对 / 有冲突时返回非 0）。

Runner 用 `pwsh` 或 `powershell` 都行，脚本按 **Windows PowerShell 5.1** 写（`#Requires -Version 5.1`），不需要装 PowerShell 7。路由读写用的 C# 源码在 `lib\TsRouteApi.cs`，首次运行会编译一次（约 2.6 秒）并把 DLL 缓存在 `state\`，之后每次加载只要几十毫秒。

日志：`state\tailnetsplit.log`。



***

## 五、DNS：曾经分了域，现在默认不做（附撤销原因）

### 5.1 先看清两边的陷阱

DNS 解析结果**决定路由命中**。所以 DNS 配错，路由表再全也没用。而这里有两个方向相反的坑：

| 配法 | 国内域名 | 海外域名 |
| --- | --- | --- |
| 全部交给 Tailscale（不做任何 DNS 处理） | 解析到阿里 / 腾讯 / 百度的**海外边缘**（155.102.x、138.113.x、148.153.x），IP 不在国内清单里 → 被路由到 exit node | ✅ 干净 |
| 全局切成国内 DNS（早期版本的做法） | ✅ 国内 IP | ❌ **被污染**。`223.5.5.5` 把 `www.google.com` 解析成 `185.45.5.35`，浏览器连到假 IP，隧道明明是通的也打不开 |

也就是说：**「全交给出口节点」和「全切国内」两头都会坏，只是坏的方向不同。**

> 早期版本踩的第二个坑更隐蔽：它只改了网卡的 **IPv4** DNS，IPv6 的 DNS 还指着家用路由器 `fd00:xxxx:xxxx::1`，而那个路由器同样返回污染地址。所以即使「切成国内」这件事做了，Google 依然打不开 —— 双引擎下漏改一半，症状和全没改一样。

### 5.2 为什么现在默认不做（2026-12-20 撤销）

分域确实能把国内站解析回国内 IP。代价是：它把一批后缀的解析权交给了**单一 DNS `223.5.5.5`**。这条依赖一旦断，付出的是十几秒而不是一点点：

NRPT 规则命中后，Windows **只**向规则里的服务器查询，**不会回退**到网卡 DNS 或 Tailscale 的 catch-all。本机实测（临时插一条指向黑洞 `192.0.2.1` 的规则，测完即删，`state/probe-nrpt-timeout.log`）：

| 场景 | 单次查询耗时 |
| --- | --- |
| 命中黑洞规则（无响应） | **16,604 ms**，结果为空 |
| 3 个不同名字串行 | **36,129 ms**（平均 12 秒/个） |
| 对照 `www.google.com` | 254 ms ✅ 不受影响 |
| 对照 `www.baidu.com` | 10 ms ✅ 不受影响 |

最后两行才是重点：故障**精确局限在命中后缀上**，海外站毫发无损。这既是好事（不会整机瘫），也是坏事 —— 一旦网络环境变化（企业网只放行内网 DNS、海外网络里 223.5.5.5 被封），**所有国内站**会同时卡十几秒后报错。一个网页首次加载要查 10~30 个域名，体感就是首页卡住一到几分钟。

收益是「国内站快一点」，风险是「国内站全关」，两者之间没有渐变、没有降级。所以默认值选了不做。

> 顺带修正一个早期误判：指向 `127.0.0.1` 这类「端口关闭」的地址会立刻 RST，单次约 1.7 秒；而真正的黑洞是 16.6 秒，差一个数量级。早期 NRPT 规模实验用 `127.0.0.1` 冒充不可达，把超时低估了十倍。

### 5.3 曾经的做法：按域名分域（现在只在显式命令下启用）

当初的实现是：Tailscale 继续接管 DNS，它在系统里留一条 catch-all 的 NRPT 规则（`. → 100.100.100.100`）；本工具不碰它，只**在上面叠一批国内域名后缀的规则**：

```
NRPT（最长后缀优先）
  .taobao.com  → 223.5.5.5       ← 本工具加的 133 条
  .baidu.com   → 223.5.5.5
  .cn          → 223.5.5.5
  .your-tailnet.ts.net → 100.100.100.100   ← Tailscale 的 MagicDNS
  .            → 100.100.100.100        ← Tailscale 的 catch-all
```

**关键点：不关 `accept-dns`、不改网卡 DNS。** 因此不存在「IPv4 改了、IPv6 没改」的那种半截状态。

这套逻辑仍然保留在 `dns-domestic` 命令里，`setup` 不再调用它。真要启用时，写入前会先用 UDP 探一次 `223.5.5.5`，不通就直接拒绝写入 —— 避免「装完才发现国内站全挂」。

### 5.4 现在的默认行为与代价

不分域时，国内域名和其他域名一样走 Tailscale 的 catch-all，**多数会解析到海外边缘**。本机实测（撤销后）：

```
www.baidu.com     -> 103.235.46.96      ← 海外边缘（新加坡/日本段）
www.taobao.com    -> 155.102.176.107    ← 海外段
www.bilibili.com  -> 148.153.56.163     ← 海外段（美国）
www.google.com    -> 142.251.153.119    ← ✅ 正常
```

443 全部可达，页面能开。实际表现是「国内站慢一些」，以及少数依赖国内 IP 的服务（验证码、部分视频源、登录风控）可能异常。这是主动选择的取舍，不是故障。

一旦真碰上 223.5.5.5 出问题，现场诊断只要一条命令：

```powershell
Resolve-DnsName www.baidu.com -Server 223.5.5.5 -Type A -DnsOnly
```

秒回（正常本机 7ms）说明不是它；卡十几秒或报错就是它，立刻 `dns-restore`。

### 5.5 清单（仅在启用 dns-domestic 时使用）

`data/cn-domains.txt`，一行一个后缀，133 条，随仓库分发。清单本身不影响默认行为（没有规则就是不分域）；真要启用时跑 `tailnetsplit.ps1 dns-domestic`，幂等增量生效。但它在写入前会先用 UDP 探一次 `223.5.5.5`，不通就**直接拒绝写入**，避免「装完才发现国内站全挂」。

清单是**手写的、可审计的**：`.cn` 一条覆盖所有 `*.cn`，其余是电商、支付、社交、出行、云、媒体等高频站的主域名。刻意不拉全量清单，原因见下表的实测：

| NRPT 规则数 | google 解析中位 | 相对基线 | 首次写入耗时 |
| --- | --- | --- | --- |
| 1 | 202.3ms | — | — |
| 201 | 201.8ms | -1ms | 23.9s |
| 1001 | 203.4ms | +1ms | 72.5s |
| 2001 | 221.3ms | +19ms | 128.8s |

**解析路径是哈希查找，规则数不影响查询性能**（1000 条时 +1ms）；但**写入是线性的**，约 70ms/条。所以规模控制在 200 条上下：覆盖日常高频站，写入 20 秒级，清单还能一眼看完。

清单外的国内站不会坏，只是回到「解析到海外边缘 → 走 exit node」的老路，慢一些但仍能打开。

### 5.6 回滚

`tailnetsplit.ps1 dns-restore`：删掉这 133 条规则，国内域名也回到 catch-all。网卡 DNS 与 `accept-dns` 全程没动，所以不需要还原。（2026-12-20 实测：134 条 → 1 条，约 40 秒，随后国内域名解析回落到海外边缘。）

### 5.7 分域开启时的实测（历史记录，供参考）

```
www.google.com    -> 142.251.157.119, 142.251.15x...     ← 海外，未污染
www.youtube.com   -> 142.251.153.4, 142.251.15x...       ← 海外，未污染
www.baidu.com     -> 183.240.99.224, 111.45.11.5         ← 国内（移动广东）
www.taobao.com    -> 120.240.195.49, 120.240.195.48      ← 国内
www.jd.com        -> 120.232.40.141, 114.67.160.150      ← 国内
www.bilibili.com  -> 183.232.239.21, 120.240.224.12      ← 国内
```

对应 `verify`：

```
国内   http://ip.3322.net     203.0.113.45      83 ms     ← 家宽公网 IP（占位值）
海外   https://api.ipify.org  198.51.100.7    1022 ms     ← exit node 公网 IP（占位值）
判定   ✅ 国内走本地家宽、海外走 exit node，两条路径确实分开
```

（`ip.3322.net` 和 `myip.ipip.net` 本身也在清单里 —— 否则 verify 的国内端点会解析到海外，把结论带偏。）

### 5.8 微信系直连：那是路由问题，不是 DNS 问题（2026-12-20 补，2026-12-22 改为可选开关）

> **默认关闭。** 这一节描述的补充网段（`data/wechat-extra-v4.txt` / `-v6.txt`）属于**可选扩展**：
> 本工具的主体是「国家级 CN 段」分流，微信清单是针对某个 App 的解析快照，会过期、也带个人取舍，
> 所以不再无条件塞进主清单。要启用：`setup -IncludeWechat`（`apply -IncludeWechat` 同样有效，
> 区别只是前者还会顺带做前提检查）；关闭：`setup -IncludeWechat:$false`（`apply -IncludeWechat:$false` 等效）
> （关闭时会把已写入的补充路由一并摘掉）。开关记在 `state.json` 的 `includeWechat` 里，
> 之后 `setup` / `apply` / `watch` 不带开关就沿用上次的选择；`task-install` 刻意**不**把这个开关写进
> 任务参数（两处都记就成了两个真相源，任务里写着 `-IncludeWechat` 的话，之后 `apply -IncludeWechat:$false`
> 也压不住 —— watch 每轮按参数走，重启后又拉回开启）。所以切完开关下一个巡检周期就生效，不必重装任务。
> 未启用时 `verify` 的第 4 节只提示「未启用」，不报红字；`status` 里补充网段也是独立一行。
> 数据文件、生成器 `tools/update-wechat-extra.ps1` 都保留，随时可重跑刷新。

抓公众号、收发消息时微信认出「你在境外」，`dns-domestic` 救不了 —— 它只决定**解析去问谁**，不决定**流量从哪走**。实测：

```
mp.weixin.qq.com  -> 203.205.232.110        解析本身没问题（国内解析器给的）
43.130.30.247:8080                          但路由命中的是 Tailscale（exit node）
240d:c040:0:40::116（IPv6 长连接）          同上
```

微信接入层本就在腾讯云香港/新加坡（`43.129/43.130/43.155/43.168/43.175`、`129.226`、`203.205`），按注册地生成的 `cn-v4` 天然不收这些段，于是全部落进 `0.0.0.0/0` → exit node。

做法是把**微信实际解析到的网段**单独拉直：

```
tools\update-wechat-extra.ps1     # 按 data\wechat-domains.txt 采样，生成补充清单
tailnetsplit.ps1 apply            # setup / apply / off 都与 cn-v4 一起写、一起摘
```

生成 `data/wechat-extra-v4.txt`（/24）与 `data/wechat-extra-v6.txt`（/32）。IPv6 不能用 /64：实测同一个微信进程会在同一大块里换不同 /64（`240d:c010:12b:4::` 与 `240d:c010:164:1::`），/64 清单必然漏。

`verify` 的微信断言以**微信进程真实建立的连接**为准，不以 DNS 答案为准 —— 微信用自己的 HTTPDNS、会缓存 IP，系统 DNS 给什么不等于它实际连什么。实测（apply + 重启微信后）：

```
补充清单   IPv4 22 条 / IPv6 3 条
实际连接   13 个进程 / 8 条连接（去重 7 个对端）：走物理 7，走 Tailscale 0
解析覆盖   17 个域名 → 113 个地址：走物理 113，走 Tailscale 0
```

边界要说清：

- **清单是快照**，微信换 IP 会漏。`verify` 里「走 Tailscale」重新冒出来，重跑生成器再 `apply` 即可。
- 微信若连了清单外的地址，刷新也可能压不住 —— 那时**抓取期间关 exit node**（`tailscale set --exit-node=`）才是唯一确定的做法。
- `off` 会按 `state.json` 记的旧清单一起摘，清单换过也不留残余路由。
- 这条路径只保证「微信看到的是国内 IP」，不保证不被风控 —— 频率、行为特征微信照样会看。



***

## 六、与「关掉 exit node + gost + TUN 规则分流」的取舍

你在 2026-03-02 的优化记录里选过后者（`dm` 上跑 gost，Windows 端 v2rayN TUN + 绕过大陆）。两条路都成立，但代价不同：



|                 | 本方案（补丁 + 路由）                               | 关 exit node + gost + TUN          |
| --------------- | ------------------------------------------ | --------------------------------- |
| 保持 exit node 语义 | ✅ 是，海外流量照旧走出口节点                            | ❌ 没了，改成代理链                        |
| 组件数             | 0 个新进程（脚本 + 计划任务）                          | +2（gost 服务、本地 TUN 客户端）            |
| 分流粒度            | 按 **IP 段**（国家 / 地区级）                       | 按 **域名 / IP / 进程**，可 geosite 精细控制 |
| DNS 分流          | 默认不分域；可选 `dns-domestic`（133 条白名单，有单点风险） | 规则引擎一体化处理（geosite）              |
| 代价              | 要自己编译 Tailscale，版本升级要重新打补丁；killswitch 保护消失 | 多一层 TUN 驱动，多两个常驻进程                |
| 维护风险            | 补丁与上游 `router_windows.go` 冲突               | 规则库 / 内核升级                        |

判断标准很简单：**只要「国内别绕美国」→ 本方案；要按域名精细分流、多出口策略 → 走代理方案。**



***

## 七、实现要点



* **只写差量**：`apply` 先读现有路由表，只补缺失项；重复执行无副作用。

* **不污染持久路由表**：全部走 `store=active` 语义（易失）。重启 / 换网后由 `watch` 重算，避免「家里写的网关，带到公司后全黑」。

* **写入走 IP Helper API，不走 netsh**：`netsh -f` 每条路由要过一次完整命令行解析，实测 3.2 ms / 条，6115 条要 20 s。改成进程内 P/Invoke `CreateIpForwardEntry2` 后，写 6115 条只要 1.5 s、删 0.85 s（详见第十五节）。代码在 `lib/TsRouteApi.cs`，编译结果缓存成 `state\TsRouteApi.ps{N}.dll`（首次编译 2.6 s，之后加载几十毫秒）。`-LegacyNetsh` 可切回老路径。

* **成败以路由表复检为准**：不解析 netsh 输出（输出是本地化的）。复检是「读一次整表 + 对整份清单核对」，不是抽 35 条 —— 读整表用 `GetIpForwardTable2`，4360 条只要 60 ms（`Get-NetRoute` 要 7.7 s）。

* **上行识别**：`.NET NetworkInterface` 枚举（毫秒级）+ 有该族网关 + 非隧道 + 非假网关（198.18/198.19），物理性用 CIM 的 `MSFT_NetAdapter.Virtual` 判定（157 ms，而 `Get-NetAdapter -Physical` 要 4.9 s）。多块物理网卡时才查接口度量排序 —— `Get-NetIPInterface` 首次要 4.2 s，单网卡机器不值得付这个钱。

* **路由清单与会话无关**：`data/cn-v4.txt`、`data/cn-v6.txt` 由 APNIC / 社区清单合并去重后压缩而成（IPv4 覆盖 285,659,136 个地址，与上游逐字节一致）。

* **CIDR 聚合压不下去这个量**：实测把这 4288 条合并 —— 容忍 0.02% 误伤只降到 4014 条（-6.4%），容忍 9.3% 误伤才到 2500 条（-42%）。所以优化方向只能是降单条成本，不是减条数。

## 八、目录



```
tailnetsplit.ps1            主脚本（status/apply/remove/watch/verify/unlock/lock/dns-*/task-*）
lib\TsRouteApi.cs           路由读写：IP Helper API v2 的 P/Invoke 封装（写/删/整表快照/查最优路由）
tools\update-cn-list.ps1    刷新并压缩国内 CIDR（无第三方依赖，IPv4/IPv6 共用 BigInteger 实现）
data\cn-v4.txt              4288 条（IPv4）
data\cn-v6.txt              1827 条（IPv6）
data\cn-domains.txt         133 条国内域名后缀（仅在手动 dns-domestic 时使用）
data\meta.json              清单来源 / 生成时间 / 条数
patches\*.patch             Tailscale 补丁（关 killswitch）
state\                      运行状态、日志、编译产物（已在 .gitignore）
```

## 九、已知限制



1. **Tailscale 升级会覆盖补丁**：升级后 `verify` 会重新变红，重打补丁即可。

2. **物理链路没有 IPv6 时**，国内 IPv6 目的地仍会走 exit node（此时建议直接关掉网卡 IPv6，或忽略）。开了 `-IncludeWechat` 也一样：`status` 会显示 `v6 0/3`，那是没有 IPv6 上行可写，不是开关没生效 —— 微信的 IPv6 长连接会继续经 exit node，IPv4 那部分照样直连。

3. **killswitch 关闭后不再防泄漏**：出口节点断线时，海外流量会… 仍走隧道（路由还在），但若隧道整体掉了，部分应用可能直连本地网络。这是分流的必然代价。

4. **6k 条路由是常态**，Windows 路由表按前缀树查找，性能影响可忽略；但 `route print` 会变长。

5. 名单是**国家级 IPv4/IPv6 段**，不含「国内 CDN 的海外边缘」这类跨域场景 —— 那种情况最终仍取决于 DNS（见第五节）。

6. **自动摘路由按「前缀 + (网卡, 下一跳)」认领**：Windows 路由没有名字字段（`TailnetSplit-CN-` 是 NRPT 规则前缀，不是路由标签），所以归属判据只能是「前缀在我们清单里，且接口 / 下一跳与 `state.json` 记录一致」。副作用是：你若手写过「同一个国内前缀、又指向同一个物理网关」的路由，exit node 关闭时会被一并摘掉；前缀相同但网关不同的不受影响。同理，`state.json` 被删除后工具不知道当初写到哪，自动摘除会跳过并记一行 INFO（不猜、不乱删）。

7. **`verify` 的出口探针只测 IPv4，但 IPv6 默认路由会被判**：分流改的是 IPv4 路由，出口探针也只走 IPv4，这样量到的才是我们真正改动的那条路径。IPv6 方向的出站因此不实测，改成看「`::/0` 最终由谁赢下」——结论行里那行 `IPv6` 就是它：`Tailscale` 赢表示海外 IPv6 也经 exit node；exit node 开着却由物理网卡赢，则打黄字告警（海外 IPv6 会直连本地线路），并说明本工具不写这条路由。想自己复核：`Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0'`，看哪条在生效。

## 十、实测记录（2026-12-19，Win11 测试机）



```
tailscale 1.106.6 (1.106.6-1-t30c547a20-g232ccd588)
exit node: 100.64.0.1 (exit-node)
上行: Wi-Fi 2 / if 17 / 192.0.2.146 / gw 192.0.2.1 / metric 50
路由: 0.0.0.0/0 -> 100.100.100.100 if 47 (Tailscale)
      ::/0      -> fd7a:115c:a1e0::53 if 47
prefs: RouteAll=true, ExitNodeID=nExampleNode, CorpDNS=true, ExitNodeAllowLANAccess=true

绑定物理源地址的出站测试（证明 killswitch 按网卡拦截）:
  223.5.5.5:53     src=192.0.2.146  OK 31ms        （src=auto 经隧道 294ms）
  114.114.114.114:53 src=192.0.2.146 OK 39ms
  223.5.5.5:443    src=192.0.2.146  ERR 10013 (forbidden by its access permissions)

DNS（经 exit node）: taobao -> 155.102.176.108 (1710ms), bilibili -> 148.153.56.162
MagicDNS 直连 100.100.100.100: self.example-tailnet.ts.net -> 100.64.0.10  ✅
```

### 10.1 开机态自愈（2026-12-20）

模拟「刚重启」的状态（killswitch 在拦、国内路由 0/4288、基线 72/47），后台跑 `watch -IntervalSeconds 10 -AutoUnlock`，不做任何人工操作：

````
00:47:53 [WARN] 物理链路被 killswitch 拦截，先解锁再写路由…
00:47:54 [INFO] 结束 killswitch 子进程 PID 38128
00:47:56 [INFO] 解锁成功：物理链路直连可用（33ms => 223.5.5.5:443）
00:47:58 [INFO] 写入完成：IPv4 4288/4288 条已生效，IPv6 1827/1827 条已生效（0.5s）
````

从开机态到分流完成 **5 秒**。

这里踩过一个坑：`AutoUnlock` 原先排在 `Invoke-Apply` **之后**。apply 一旦因 killswitch `throw`，就直接跳进 `catch` 进入退避，解锁那段永远执行不到 —— 装了开机任务也永远恢复不了分流。现在顺序是「先解锁、再写路由」。

### 10.2 防呆实测（2026-12-20）

**A. 故意把顺序记反：不 unlock，直接 apply**

```
[WARN] 提示：Tailscale 仍在接管 DNS，国内域名可能被解析到海外边缘…
[WARN] 检测到 killswitch 拦截（blocked），自动解锁后再写路由…
[INFO] 结束 killswitch 子进程 PID 37004
[INFO] 解锁成功：物理链路直连可用（62ms）
[INFO] 自动解锁成功，继续写路由。
[INFO] 写入完成：IPv4 4288/4288，IPv6 1827/1827（0.6s）
```

apply 前 72 条 → apply 后 4360 条（72 + 4288），一次成功，没有 ERROR。

**B. 一条 `setup`（killswitch 在拦、DNS 被接管）**

> 2026-12-19 的历史记录：当时 `setup` 还内含 DNS 分域。2026-12-20 撤销该默认行为后，`setup` 只写路由（原因见第五节）。

```
[INFO] === setup：DNS 分流 → 写路由（killswitch 会自动处理）===
[INFO] 上行 Wi-Fi 2；国内域名后缀 133 条；国内 DNS 223.5.5.5
[INFO] NRPT 规则：新增 133 条，删除 0 条，当前应有 133 条。
[INFO] 国内域名抽样：www.baidu.com -> 111.45.11.5, 183.240.99.224
[INFO] DNS 分域已生效：国内域名走国内解析器，其余交给 Tailscale（经 exit node）。
[WARN] 检测到 killswitch 拦截（blocked），自动解锁后再写路由…
[INFO] 解锁成功（13ms）
[INFO] 写入完成：IPv4 4288/4288，IPv6 1827/1827（0.4s）
[INFO] === setup 完成 ===
```

路由 72/47 → 4360/1874（72+4288 / 47+1827）。

**速度实测**（本机 Win11 + PS 5.1，提权）：

- 首次 `dns-domestic` 约 **36 秒**（仅在显式启用该可选命令时）：其中 133 条 NRPT 写入约 18 秒（`Add-DnsClientNrptRule` 约 135ms/条），其余是清 DNS 缓存与冷缓存下的一次抽样解析
- 清单没变时重跑 **< 1 秒**（幂等：按 Namespace 算差量，无变化就跳过缓存刷新与抽样）
- 路由写入只要 0.4~0.6 秒，不是瓶颈
- `setup`（只写路由）现约 **3 秒**；含已存在的分域规则时 `dns-domestic` 幂等跳过，不额外耗时

清单要加很多条时的参考：NRPT 写入是线性的，1000 条约 72 秒、2000 条约 129 秒；但解析性能不受影响（见 5.5 表）。

## 十一、验证状态（诚实版）



| 环节                                         | 状态                                                                                                   |
| ------------------------------------------ | ---------------------------------------------------------------------------------------------------- |
| exit node 吃全部流量（0/0 + ::/0 + DNS）          | ✅ 实测确认                                                                                               |
| 物理链路本身可用（绑定源地址 53 端口直连 31ms）               | ✅ 实测确认                                                                                               |
| killswitch 按网卡拦截非 53 端口（含海外目标）             | ✅ 实测确认（10013）                                                                                        |
| 补丁 `git apply --check` 通过、`gofmt` 语法通过     | ✅ 确认                                                                                                 |
| 补丁的完整编译                                    | ⚠️ 本机 go 1.27.5 与该提交的 `go-json-experiment` 依赖不匹配（`undefined: json.SkipFunc`，与本补丁无关），需用你平时构建该分支的工具链验证 |
| `apply` 实际写入路由                             | ✅ 已提权实测：IPv4 4288/4288、IPv6 1827/1827 全部生效，0 失败（全量核对，写 + 核对 0.5s，全程 2.7s）                            |
| **DNS 分域（133 条 NRPT）**                     | ✅ 曾提权实测（2026-12-20 撤销默认启用，保留为可选命令）：google/youtube 解析到 `142.251.15x`（未污染），baidu/taobao/jd/bilibili 全部解析到国内 IP；`verify` 国内出口 `203.0.113.45`、海外 `198.51.100.7`（占位值）。撤销原因：`223.5.5.5` 单点不可达时单次查询 16.6 秒且不回退（见 5.2） |
| NRPT 规模与解析性能                              | ✅ 实测：1 / 201 / 1001 / 2001 条规则下 google 解析中位 202.3 / 201.8 / 203.4 / 221.3ms —— 查询是哈希查找，规则数基本无影响 |
| `remove` 摘除路由                              | ✅ 已实测：6115 条全部摘除，路由表回到 72/47（1.2s）                                                                   |
| 幂等性（连跑两次 `apply`）                          | ✅ 已实测：第二次 0 条差量、1.2s                                                                                 |
| 双引擎跑通（pwsh 7.6.4 + Windows PowerShell 5.1） | ✅ `status` / `verify` / `apply -DryRun` / `off -DryRun` / `panic -DryRun` / `on -DryRun` 全部实跑        |
| `-DryRun` 的重复安全（apply/remove/dns）          | ✅ 实测：`dns-restore -DryRun` 前后 NRPT 0→0、网卡 DNS 8.8.8.8→8.8.8.8、缓存 0→0，一个写操作都没做                        |
| DLL 缓存被破坏后自愈                               | ✅ 实测：故意写成 8 字节垃圾，自动重编回 11264 B，第二次运行无告警                                                              |
| `verify` 的出口实测（真发 HTTP）                    | ✅ 实测两种状态：路由未写时两方向返回同一个 exit node IP（判定为「国内也在绕海外」）；写入后国内 blocked、海外仍通（判定为「配置对但走不通」）                   |
| `status` 告警摘要 / `log` 动作                   | ✅ 实测：`status` 末尾列出最近 3 条 WARN 并打印日志与 `state.json` 路径；`log -Lines 6` 正常着色输出                           |
| `update-cn-list.ps1` 在 PS 5.1 下可用          | ✅ 实测：`Get-BitLength` 与 .NET 5+ 原生 `GetBitLength()` 对拍 15 个边界值全一致，PS 5.1 / 7 结果相同                     |
| 回退路径 `-LegacyNetsh`                        | ✅ 已提权实测：apply 43.2s（写入 18.0s）/remove 39.5s，6115 条全成功，表复原 72/47                                       |
| 多网卡 / 无 IPv6 / 有 Clash-TUN 的机器             | ⚠️ 逻辑上已覆盖（第四节、第十三节），但只在一台 Win11 测试机上验证过，别人机器首次请先 `status` 看选中的网卡                                     |

跑完 `apply` 后，用 `verify` 的三条判据自证：国内 IP → 物理网卡、海外 IP → Tailscale、物理链路自检 `ok`。

## 十二、观测与还原：看清现状，再一秒止血

### 12.1 三个观察入口

想知道「到底走哪条路、实际从哪出去」，用这三个，不用猜：

`verify`**&#x20;—— 五段式体检（推荐先跑这个）**



```
== 1. 路由命中（内核视角：这个目的地会从哪块网卡出去）==
  目的地            方向    命中接口                下一跳
  223.5.5.5         国内    Wi-Fi 2 (if 17)         192.0.2.1
  1.1.1.1           海外    Tailscale (if 47)       100.100.100.100
  100.64.0.11       tailnet Tailscale (if 47)       直连（同 tailnet）

== 2. 实测出口（真发 HTTP 请求，看公网看到的是谁）==
  方向       查询端点                     出口公网 IP           耗时
  国内       https://myip.ipip.net   —                 
      原因：blocked — An attempt was made to access a socket ...
  海外       https://api.ipify.org    198.51.100.7      1040 ms

== 3. 物理链路自检（IP 直连，不经 DNS）==
  blocked  ...（源地址 192.0.2.146，目标 223.5.5.5 / 1.1.1.1:443）

== 5. 覆盖对账（内核最终会选哪条路由）==
  抽样 200 条（v4 140 / v6 60；补充段 25 条全量）
  结果：核对 225 条，命中物理网卡 224，被别的规则抢走 1（78 ms）
  ✗ 43.130.30.0/24             实际命中 43.130.30.0/25 → Tailscale (if 38) gw 100.100.100.100  （补充段）

== 6. 结论 ==
  路由    国内 4288/4288 条指向 Wi-Fi 2（gw 192.0.2.1）
  出站    国内被 killswitch 拦住（路由写对了也出不去）
          海外 ok，公网 IP 198.51.100.7
  IPv6  Tailscale（if 38，路由度量 0） 胜 Wi-Fi 2（if 15，路由度量 256） —— 海外 IPv6 经 exit node
  覆盖    核对 225 条，1 条被别的规则抢走（要让它非 0 退出用 -Strict）
  判定    ❌ 配置对但走不通：killswitch 仍在拦物理链路，国内流量实际出不去
```

第 1 段回答「内核认为你会走哪」，第 2 段回答「实际上公网看到你是谁」——**这两件事经常不一致**，上面这份真实输出就是典型：路由 4288/4288 全对，但 `killswitch` 让国内流量一个包都出不去。只看路由会得出「一切正常」的错误结论。

测出口的做法是**刻意不绑源地址**：让内核按路由表决定，测出来的才是真实结果。国内方向打国内 IP 上的查询服务（`myip.ipip.net`，备用 `ip.3322.net`），海外方向打海外服务（`api.ipify.org`），系统代理一律关掉，否则看到的不是真出口。

一个边界：查询用的是**域名**，所以 DNS 也参与决定出口。国内方向的端点（`myip.ipip.net` / `ip.3322.net`）只有做了 `dns-domestic` 才会解析到国内服务器、走本地；默认不分域时它们会被解析到海外边缘，于是「国内」请求其实也走 exit node —— 这不算误报，它如实反映了当前流量路径。第 4 段在「两个方向 IP 相同」时会把这个可能性一并列出。

`verify -NoProbe` 跳过第 2 段，只看路由，秒回。

`status`**&#x20;—— 一屏现状 + 最近 3 条告警**

除了开关 /exit node / 上行 / 已写路由数，末尾会列出最近 500 行日志里的 WARN/ERROR（最多 3 条），并打印日志与 `state.json` 的完整路径。

`status` 里还有一行 **watch 心跳**：`12s 前（PID 16036，间隔 30s，第 118 轮）`。它回答的是「常驻进程还活着吗」——「任务已注册」只说明有东西会被拉起，卡死、被结束、空转都看不出来。心跳由 `watch` 每轮自己写进 `state\heartbeat.json`（几十字节，独立于 `state.json`，不参与锁竞争）。超过 `3 × 间隔`（默认 90 秒）显示黄色「心跳停滞」，超过 `10 × 间隔` 变红并给出重启命令；文件不存在则提示「无心跳（旧版本…）」，不报错。

`state.json` 旁边还有一行 **暂停原因**：exit node 被关掉后，本工具会把自己的国内路由摘掉并记账，这里显示「exit node 未启用，…已自动摘除国内路由（重新启用 exit node 后自动恢复）」。它只在总开关是 `on` 时出现 —— `PAUSED` 是用户意图，优先级更高，那种情况下只显示「停用时间/原因」。

暂停态下 `status` 会把国内路由行写成 `0/4288 条已指向 …（已按 exit node 关闭暂停摘除，属预期）`、微信补充写成「已随暂停摘除」、`上次写入` 后面注明「这是暂停前最后一次」—— 否则 `0/N`、`已启用（0/22 已生效）` 这类字样读起来像故障。

`state.json` / `PAUSED` / `dns-backup.json` 都按「同目录临时文件 → 一步替换」写入，所以并发跑 `status` / `verify` 不会读到半截 JSON；`apply` / `remove` 执行期间独占 `state\.lock`，watch 与手动命令不会同时改路由表和账本（watch 抢不到只记一行 INFO 并跳过本轮）。

`log`**&#x20;—— 直接看日志尾部**

`tailnetsplit.ps1 log`（默认 40 行），`log -Lines 120` 看更多。`[WARN]` 黄色、`[ERROR]` 红色，扫一遍就知道发生过什么。

文件位置（都在 `state\`，已 gitignore）：



| 文件                   | 内容                                                        |
| -------------------- | --------------------------------------------------------- |
| `tailnetsplit.log`   | 全部动作日志，一行一条，带时间戳和级别                                       |
| `state.json`         | 上次 apply 的结构化结果：上行、计划 / 实际写入条数、核对通过数、耗时、`mode`（api/netsh）、`pausedByExitNode` / `pausedAt` / `forced`（exit node 自动摘除的记账） |
| `PAUSED`             | 存在即表示总开关已 off                                             |
| `.lock`              | 0 字节单写者锁：`apply` / `remove` 期间独占打开，别的写者（含 `watch`）拿不到就跳过本轮；进程退出时由内核自动释放，不需要、也不应该删它 |
| `heartbeat.json`     | `watch` 每轮覆盖写一次：时间、PID、间隔、轮次、版本；`status` 用它判断常驻进程是否还活着 |
| `TsRouteApi.ps7.dll` | C# 编译缓存，删掉只会触发一次 2.6 秒重编译                                 |

### 12.2 一秒还原：三个粒度

按「恢复速度」排序：



| 命 令                              | 恢复时间       | 做了什么                                                 | 什么时候用                                |
| -------------------------------- | ---------- | ---------------------------------------------------- | ------------------------------------ |
| `panic`                          | **不到 1 秒** | 停 Tailscale 服务 → 隧道和 exit node 的路由一起消失，全网直连；随后再清国内路由 | 国内站点大面积打不开、或路由明显错乱，先止血               |
| `off`                            | 几秒～半分钟     | 写 `state\PAUSED` 标记 + 删掉 6115 条国内路由                  | 想让分流整体停用，但保留 tailnet 连接              |
| `off -RestoreTailscale` / `lock` | 约 5 秒      | 额外重启 Tailscale 服务，把 killswitch 也恢复                   | 之前用 `unlock` 关过 killswitch，想彻底回到出厂状态 |

三个设计要点：



1. `off`**&#x20;是真开关，不是一次性动作**。`state\PAUSED` 存在期间，`watch` 每个周期都直接空转（日志只记一次），`apply` 会**拒绝执行**并提示先跑 `on`。所以就算开机任务天天跑，也不会把路由偷偷写回来。

2. `panic`**&#x20;先停服务、再清路由**，顺序是刻意的：停服务是瞬时操作，路由清理哪怕花半分钟也不影响 —— 那时它们指向的仍是可用本地网关，不背锅。

3. `panic`**&#x20;会切断 tailnet 连接**。如果你是经 tailnet 远程连这台机器，用 `off` 而不是 `panic`。

恢复分流：`pwsh -File .\tailnetsplit.ps1 on`（`panic` 后先 `Start-Service Tailscale`）。

最彻底的卸载顺序：`off` → `task-remove` → 需要的话还原 Tailscale（`[Environment]::SetEnvironmentVariable('TS_ALLOW_NON_DEFAULT_ROUTES',$null,'Machine')` + 重启服务）。



***

## 十三、泛化：搬到别人的 Windows 上会怎样

「找上行网卡」是这类脚本最容易在别人机器上翻车的地方。本脚本的上行选择是四层判据，从强到弱：



| 顺序 | 判据                                                                              | 解决什么                                                       |
| -- | ------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| 1  | `-UplinkAlias` 显式指定                                                             | 上面全猜错时的人工兜底（名字同网卡属性里的 Name，也就是「网络连接」里显示的名字）                |
| 2  | 物理网卡集合（`MSFT_NetAdapter.Virtual=False`，5 分钟缓存；老系统退回 `Get-NetAdapter -Physical`） | 排除 Clash/mihomo、WireGuard/Wintun、Hyper-V、VMware 这些伪装成网卡的隧道 |
| 3  | 名称 / 描述关键字排除 + `NetworkInterfaceType = Tunnel`                                  | 第 2 层查不到时（没有 CIM / 没有 NetAdapter 模块）退化用它                   |
| 4  | 必须「有该族网关」且网关不是 `198.18.x`/`198.19.x`                                            | 假网关（TUN 的默认路由）写进去只会黑洞                                      |

只有在**该族里能当上行的候选多于一个**时，才去查 `InterfaceMetric` 取最小的一条（也就是系统自己会选的那条）—— `Get-NetIPInterface` 首次要 4.2 秒，单网卡机器不值得为它付这个钱。

各种机器的具体情况：



| 场景                           | 结果                                                         |
| ---------------------------- | ---------------------------------------------------------- |
| 有线 + 无线都在用（本机）               | 按度量值选（有线的度量通常更小）；插拔网线时 `watch` 30 秒内自动重算                   |
| 只有有线 / 只有无线                  | 正常，选到唯一那条                                                  |
| 几块物理网卡（双口主板、USB 网卡）          | 度量最小的胜出；想固定就 `-UplinkAlias`                                |
| 装着 Clash /v2rayN / WireGuard | 它们的 TUN 会被第 2、3、4 层拦下；不会把 4000+ 条路由写进假网卡                   |
| 没有 IPv6（或运营商不给）              | `Get-Uplink IPv6` 返回空，只写 IPv4 部分，不报错                       |
| 只有 Windows PowerShell 5.1    | 已验证可跑（`status`/`apply -DryRun`/`off -DryRun` 双引擎实跑过）       |
| 网卡被改名（`Wi-Fi 2` → `WLAN`）    | `state.json` 里的旧网卡名失效时，`remove`/`off` 会退回「当前上行」再匹配一遍，仍能摘干净 |
| 开机早期还没有网络                    | `watch` 记一条日志后空转等待，不刷错误                                    |

`apply` 前还会做两个合理性检查（只告警不阻止）：该网卡上确实存在 IPv4 默认路由；网关 ping 得通。任一条不过，先把 `off` 记在手边。

已知的不可泛化点（诚实说明）：**IPv6 的&#x20;**`fe80::`**&#x20;链路本地下一跳**在写路由时必须带上出接口索引（scope id），脚本已经在 `lib\TsRouteApi.cs` 里按 `fe80::/10` 自动补上；但如果对方机器上同一个前缀已有 VPN 下发的路由，本工具写的是同前缀的另一条（不同接口），Windows 会按度量挑 —— 想强制走本地就调小该接口度量，或把 VPN 路由的度量放大。

别人机器上的落地步骤只有三步：`status` 看选中的是哪块网卡 → 不对就 `-UplinkAlias` → `apply`。



***

## 十四、仓库

已初始化为 git 仓库，分支 `main`，含一次初始提交（12 个文件）。



```
# 推到你自己的仓库
git remote add origin git@github.com:<你的账号>/tailnetsplit.git
git push -u origin main
```

三条入库约定：



1. `.gitattributes` 写 `* text=auto eol=lf`，**强制 LF 入库**。原因是 `patches\*.patch` 一旦被 CRLF 污染，在别人的 Linux/macOS 或 WSL 上 `git apply` 就有概率失败；`.ps1` 用 LF 对 PowerShell 5.1 和 7 都没有影响（已实测）。

2. `state\`（运行状态、日志、`PAUSED` 标记）与 `*.log` 在 `.gitignore` 里，不入库 —— 里面的网卡名 / IP 是本机私货。

3. 仓库里的内网地址是**脱敏后的占位值**：网段用 RFC 5737 文档地址（`192.0.2.0/24`）、tailnet 用 `example-tailnet.ts.net`、出口节点用 `exit-node`。照着数字抄不会通，但结论和判断依据不受影响。`verify` 里的出口节点 IP 是运行时从 `tailscale status --json` 取的，代码里没有写死。

许可证：MIT（见 `LICENSE`）。

`data\` 的两个 CIDR 清单（约 105KB）和 `cn-domains.txt` 都随仓库走，克隆下来直接能 `apply`，不必先联网拉清单；CIDR 想更新就 `tools\update-cn-list.ps1`，域名清单直接编辑 `data\cn-domains.txt` 后重跑 `dns-domestic`（仅在启用分域时）。



***

## 十五、性能实测（提权实跑，2026-12-19）

数据面**零开销**：脚本不在转发路径上，没有 TUN、没有用户态进程、没有包改写。写完路由就退出，转发由 Windows 路由表完成。国内目的地反而更快（31ms 直连 vs 294ms 经 exit node）。

### 15.1 从 netsh 换成 IP Helper API（核心优化）

`netsh -f` 本质是「把每行命令解析一遍，再逐条调 `CreateIpForwardEntry`」。6115 条就要 6115 次命令行解析，实测 3.2 ms / 条。既然底层就是这个 API，不如直接调它，跳过命令行。

改成 `lib/TsRouteApi.cs`（P/Invoke `CreateIpForwardEntry2` / `GetIpForwardTable2` / `GetBestRoute2`）后，同一台机器同一天的对比：



| 项目                          | netsh 版                 | IP Helper API 版                           | 提升    |
| --------------------------- | ----------------------- | ----------------------------------------- | ----- |
| 写 6115 条（4288 v4 + 1827 v6） | 21.0 s                  | **1.52 s**（v4 0.14 ms / 条、v6 0.51 ms / 条） | 14×   |
| 删 6115 条                    | 47–58 s                 | **0.85 s**                                | 60×   |
| 读整表（4360 条）                 | 7.7–9.4 s               | **0.06 s**                                | 130×  |
| 单次查「某目的地走哪条路由」              | 540 ms（`Find-NetRoute`） | **< 1 ms**（`GetBestRoute2`）               | 500×+ |

端到端（含 PowerShell 启动、网卡探测、killswitch 自检）：



| 命令                | 优化前     | 优化后（DLL 已缓存）                        | 首次运行（要编译 C#） | `-LegacyNetsh` 回退 |
| ----------------- | ------- | ----------------------------------- | ------------ | ----------------- |
| `apply`           | 49.3 s  | **2.7 s**（其中真正的写入 + 全量核对 **0.5 s**） | +2.6 s       | 43.2 s            |
| `apply`（幂等复跑，无差量） | 约 30 s  | **1.2 s**                           | —            | —                 |
| `remove`          | 47–58 s | **1.2 s**                           | +2.6 s       | 39.5 s            |

`remove` 从 50 秒降到 1.2 秒，对「出问题要马上还原」这个需求意义最大。

上表是稳态数字（`state\TsRouteApi.ps7.dll` 已存在）。**第一次在别人机器上跑会多 2.6 秒**—— 那一次要把 C# 编译成 DLL，之后就只走加载。`state\` 被删了也会重新付一次。

### 15.2 顺带干掉的四条 CIM 慢路径

profiling 时发现 apply 的 10 秒里只有 1.5 秒在写路由，其余全在几条「顺手写的 PowerShell cmdlet」上。同一台机器实测（新进程内首次）：



| 调用                                  | 耗时        | 换成什么                                                      | 现在      |
| ----------------------------------- | --------- | --------------------------------------------------------- | ------- |
| `Add-Type`（每次重编译 C#）                | 2.6 s     | 编译成 DLL 缓存进 `state\`                                      | \~50 ms |
| `Get-NetAdapter`                    | 5.2 s     | `Get-CimInstance MSFT_NetAdapter -Filter "Virtual=FALSE"` | 157 ms  |
| `Get-NetAdapter -Physical`          | 4.9 s     | 同上                                                        | 157 ms  |
| `Get-NetIPInterface`                | 4.2 s     | 只在「多块物理网卡都能当上行」时才调                                        | 1 卡机器 0 |
| `Test-Connection -Count 1`（ICMP 被拦） | 4.0 s（超时） | .NET `Ping` 带 800ms 超时                                    | ≤0.8 s  |
| `Get-NetIPAddress`（取源地址）            | 2–4 s     | 枚举网卡时顺手带出来                                                | 0       |
| `Get-CimInstance Win32_Process`     | 1.0 s     | 先 `Get-Process` 快速筛，没有就返回                                 | 0       |

注意 `Add-Type` 缓存是**按 PowerShell 大版本**分文件存的（`TsRouteApi.ps7.dll` / `.ps51.dll`），因为 5.1 和 7 的 CLR 不通用。DLL 放在 `state\`（已 gitignore），删掉只会触发一次 2.6 s 重编译。

### 15.3 为什么不是「把 4288 条合并成更少的条数」

试过了，没戏（`state\aggregate-analysis.ps1`，纯计算不提权）：



| 允许误伤      | 条数       | 降幅       | 误伤地址数          |
| --------- | -------- | -------- | -------------- |
| 0（K=0）    | 4288     | —        | 0              |
| 0.021%    | 4014     | -6.4%    | 58,624         |
| 0.105%    | 3704     | -13.6%   | 300,032        |
| 0.529%    | 3338     | -22%     | 1,510,144      |
| **9.34%** | **2500** | **-42%** | **26,678,272** |

K=0 就是 4288 条，说明上游清单本身就是零误伤的最简 CIDR 分解，没有压缩空间。想砍一半条数得容忍近 10% 的国内地址走海外 —— 那这个工具就没意义了。**所以优化只能落在单条成本上。**

### 15.4 剩下的开销

`apply` 2.7 秒里，约 2 秒是 PowerShell 启动 + 脚本解析 + `tailscale status` 子进程 + killswitch 自检，这部分与路由条数无关，条数从 6115 涨到 61150 也基本不变。

`watch` 稳态（旧版实测，机制未变）：180s 内 CPU **3.19s（1.77% 单核）**，工作集 **183MB**、峰值 187MB。`watch` 每轮不读整表（用 .NET 枚举网卡，毫秒级），整表只在 `apply`/`status` 读。

### 15.5 实测暴露并修掉的 bug（都是跑出来的，不是推出来的）



* `remove`**&#x20;在有路由时直接抛异常**，一条都摘不掉。原因：`('{0}|{1}' -f [int]$r.ifIndex, (Format-NextHop $r.NextHop))` 这种写法放在方法实参或下标里时，逗号被解析成参数分隔符，`-f` 只拿到一个参数。之前的 `-DryRun` 因为表里恰好没有这些路由、短路求值跳过了这一句，把 bug 藏住了。

* `watch`**&#x20;的失败重试没有上限**：killswitch 没解除时每轮都尝试写并失败，10s 间隔下 CPU 7.5% 单核、日志每轮刷 5 行 ERROR。改成指数退避（10s → 20s → 40s … 封顶 5 分钟）+ 单行错误。

* **老 API&#x20;**`CreateIpForwardEntry`**&#x20;不接受&#x20;**`Metric=0`，返回 160 `ERROR_BAD_ARGUMENTS`。必须用 `CreateIpForwardEntry2`（`Metric=0` 表示「由系统按接口度量算」，与 netsh 默认行为一致）。

* **IPv6 link-local 下一跳必须带 scope id**：`fe80::/10` 的 `SOCKADDR_INET` 要把 scope id（偏移 24）填成出接口索引，否则写进去的路由不可用。

* **删除不要自己拼行**：直接拿快照里的原始行去 `DeleteIpForwardEntry2`。metric /scope id 对不上会返回 1168 `NOT_FOUND`。

想自己复核：`apply` 后立刻 `Measure-Command { Get-NetRoute -AddressFamily IPv4 }`，能直接看到 0.3s → 7.7s 的落差；或者对比加 `-LegacyNetsh` 跑一次的时间。

### 15.6 第二轮 review 后修掉的问题

一轮外部 review（Gemini 对照本 commit 提了 8 条）逐条复核后的结果。**只有 4 条是真会咬人的，其余是本机不触发但泛化会踩的隐患**，判据都写在这里：



| 问题                                                                    | 触发条件                                             | 实测判据                                                                                                                         |
| --------------------------------------------------------------------- | ------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------- |
| `dns-restore -DryRun` 仍然真删 NRPT、重置网卡 DNS、清缓存                          | 任何人跑 `dns-restore -DryRun`                       | 改前只拦了 `tailscale set` 一行。改后跑一遍：NRPT 0→0、网卡 DNS 8.8.8.8→8.8.8.8、缓存 0→0                                                        |
| 提权时 `-DnsServers` 用逗号拼成单字符串，`-File` 模式不会拆回数组                          | 非管理员跑 `dns-domestic`（会走提权）                       | `-File` 模式下 `"a,b"` 绑成 `@('a,b')` 一个元素，`Set-DnsClientServerAddress` 必失败。入口已加拆分，实测日志从 `8.8.4.4,9.9.9.9` 变成 `8.8.4.4, 9.9.9.9` |
| 缓存的 DLL 损坏后**永久**退化成 netsh                                            | 杀软隔离、写入截断、CLR 换代                                 | 把 DLL 改成 8 字节垃圾：旧代码每次加载都失败→全程 netsh；新代码打印 WARN 并从 `.cs` 重编回 11264 B，第二次跑无任何告警                                                |
| `update-cn-list.ps1` 用了 `BigInteger.GetBitLength()`，**PS 5.1 没有这个方法** | 别人的机器只有系统自带 5.1                                  | 5.1 实测抛 `does not contain a method named 'GetBitLength'`。改成自实现 `Get-BitLength`，与 .NET 5+ 原生方法对拍 15 个边界值（含 2^127）全一致          |
| `unlock` 成功路径的日志写成 `Write-Log "…{0}" -f $x`（括号没包住）                    | `unlock` 且自检通过                                   | **不是「报错」，是静默丢参数**：`Write-Log` 是普通函数，未识别参数进 `$args` 不报错，结果日志里 `{0}` 原样打印、`$Error` 也是空的                                        |
| MagicDNS 自检用 `$env:COMPUTERNAME` 拼域名                                  | tailnet 节点名被改过（`tailscale set --hostname` 或后台改名） | 本机 `COMPUTERNAME` 恰好等于节点名，**这条在本机不触发**。别人改名后会解析失败并被误判成「MagicDNS 失效」，把 NRPT 规则撤掉。改用 `status --json` 的 `Self.DNSName`          |
| 驱动把物理网卡标成 `Virtual=TRUE` 时找不到上行                                       | USB 网卡盒、4G/5G 模块、厂商 NDIS 中间层                     | mock 掉物理集合（只给 ifIndex 999）后，旧逻辑空手而归，新逻辑退回关键字过滤选中 Wi-Fi 2 并打 WARN 说明原因                                                        |
| 风格：API 调用没显式 `[string[]]`                                             | —                                                | `@()` 保证是数组、PowerShell 会自动转，风险为零；统一加上只为一致性                                                                                   |

另外给 `Write-Log` 加了 `[CmdletBinding()]`。这一条不是修 bug，是**把这个 bug 类堵死**：普通函数会把参数名拼错静默塞进 `$args`，加了之后 `Write-Log "x{0}" -f 'y'` 立刻报 `A parameter cannot be found that matches parameter name 'f'`。加完再跑 status /verify/apply /remove/dns-domestic /dns-restore 六条 DryRun，全部无参数错误，说明仓里没有第二处同类写法。