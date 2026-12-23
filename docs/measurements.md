# 实测记录与性能数据

> 从原 README 的三个实测小节（原第十/十一/十五节）与 5.8 的证据移出；README 的中文序号已取消。
> 子节编号已重排（10.x → 2.x、15.x → 4.x）；历史版本对应的旧编号仍见 CHANGELOG。

## 1. 微信系直连的实测证据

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

## 2. 实测记录（2026-12-19，Win11 测试机）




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

### 2.1 开机态自愈（2026-12-20）

模拟「刚重启」的状态（killswitch 在拦、国内路由 0/4288、基线 72/47），后台跑 `watch -IntervalSeconds 10 -AutoUnlock`，不做任何人工操作：

````
00:47:53 [WARN] 物理链路被 killswitch 拦截，先解锁再写路由…
00:47:54 [INFO] 结束 killswitch 子进程 PID 38128
00:47:56 [INFO] 解锁成功：物理链路直连可用（33ms => 223.5.5.5:443）
00:47:58 [INFO] 写入完成：IPv4 4288/4288 条已生效，IPv6 1827/1827 条已生效（0.5s）
````

从开机态到分流完成 **5 秒**。

这里踩过一个坑：`AutoUnlock` 原先排在 `Invoke-Apply` **之后**。apply 一旦因 killswitch `throw`，就直接跳进 `catch` 进入退避，解锁那段永远执行不到 —— 装了开机任务也永远恢复不了分流。现在顺序是「先解锁、再写路由」。

### 2.2 防呆实测（2026-12-20）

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

> 2026-12-19 的历史记录：当时 `setup` 还内含 DNS 分域。2026-12-20 撤销该默认行为后，`setup` 只写路由（原因见 [dns.md](dns.md)）。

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

清单要加很多条时的参考：NRPT 写入是线性的，1000 条约 72 秒、2000 条约 129 秒；但解析性能不受影响（见 [dns.md](dns.md) 的 1.5）。

## 3. 验证状态（诚实版）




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
| 多网卡 / 无 IPv6 / 有 Clash-TUN 的机器             | ⚠️ 逻辑上已覆盖（[README](../README.md) 的「日常注意事项」、[internals.md](internals.md) 的泛化），但只在一台 Win11 测试机上验证过，别人机器首次请先 `status` 看选中的网卡                                     |

跑完 `apply` 后，用 `verify` 的三条判据自证：国内 IP → 物理网卡、海外 IP → Tailscale、物理链路自检 `ok`。

***

## 4. 性能实测（提权实跑，2026-12-19）


数据面**零开销**：脚本不在转发路径上，没有 TUN、没有用户态进程、没有包改写。写完路由就退出，转发由 Windows 路由表完成。国内目的地反而更快（31ms 直连 vs 294ms 经 exit node）。

### 4.1 从 netsh 换成 IP Helper API（核心优化）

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

### 4.2 顺带干掉的四条 CIM 慢路径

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

### 4.3 为什么不是「把 4288 条合并成更少的条数」

试过了，没戏（`tools\aggregate-analysis.ps1`，纯计算不提权，可以自己跑一遍复现）：



| 允许误伤      | 条数       | 降幅       | 误伤地址数          |
| --------- | -------- | -------- | -------------- |
| 0（K=0）    | 4288     | —        | 0              |
| 0.021%    | 4014     | -6.4%    | 58,624         |
| 0.105%    | 3704     | -13.6%   | 300,032        |
| 0.529%    | 3338     | -22%     | 1,510,144      |
| **9.34%** | **2500** | **-42%** | **26,678,272** |

K=0 就是 4288 条，说明上游清单本身就是零误伤的最简 CIDR 分解，没有压缩空间。想砍一半条数得容忍近 10% 的国内地址走海外 —— 那这个工具就没意义了。**所以优化只能落在单条成本上。**

### 4.4 剩下的开销

`apply` 2.7 秒里，约 2 秒是 PowerShell 启动 + 脚本解析 + `tailscale status` 子进程 + killswitch 自检，这部分与路由条数无关，条数从 6115 涨到 61150 也基本不变。

`watch` 稳态（旧版实测，机制未变）：180s 内 CPU **3.19s（1.77% 单核）**，工作集 **183MB**、峰值 187MB。`watch` 每轮不读整表（用 .NET 枚举网卡，毫秒级），整表只在 `apply`/`status` 读。

### 4.5 实测暴露并修掉的 bug（都是跑出来的，不是推出来的）



* `remove`**&#x20;在有路由时直接抛异常**，一条都摘不掉。原因：`('{0}|{1}' -f [int]$r.ifIndex, (Format-NextHop $r.NextHop))` 这种写法放在方法实参或下标里时，逗号被解析成参数分隔符，`-f` 只拿到一个参数。之前的 `-DryRun` 因为表里恰好没有这些路由、短路求值跳过了这一句，把 bug 藏住了。

* `watch`**&#x20;的失败重试没有上限**：killswitch 没解除时每轮都尝试写并失败，10s 间隔下 CPU 7.5% 单核、日志每轮刷 5 行 ERROR。改成指数退避（10s → 20s → 40s … 封顶 5 分钟）+ 单行错误。

* **老 API&#x20;**`CreateIpForwardEntry`**&#x20;不接受&#x20;**`Metric=0`，返回 160 `ERROR_BAD_ARGUMENTS`。必须用 `CreateIpForwardEntry2`（`Metric=0` 表示「由系统按接口度量算」，与 netsh 默认行为一致）。

* **IPv6 link-local 下一跳必须带 scope id**：`fe80::/10` 的 `SOCKADDR_INET` 要把 scope id（偏移 24）填成出接口索引，否则写进去的路由不可用。

* **删除不要自己拼行**：直接拿快照里的原始行去 `DeleteIpForwardEntry2`。metric /scope id 对不上会返回 1168 `NOT_FOUND`。

想自己复核：`apply` 后立刻 `Measure-Command { Get-NetRoute -AddressFamily IPv4 }`，能直接看到 0.3s → 7.7s 的落差；或者对比加 `-LegacyNetsh` 跑一次的时间。

### 4.6 第二轮 review 后修掉的问题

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