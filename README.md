# TailnetSplit

在 Windows 上开着 Tailscale exit node，但让**中国大陆目的地**走本地物理链路，其余流量继续走出口节点。

> 本文档与代码由豆包（AI）生成，2026-12-19。所有结论都基于一台 Windows 11 测试机实测（Tailscale 1.106.6），
> 实测方法和原始数据见「实测记录」一节。



***

## 一、先给结论



1. **是，exit node 默认吃全部流量**：启用后 Tailscale 在路由表里写入

   `0.0.0.0/0`（IPv4）和 `::/0`（IPv6），下一跳 `100.100.100.100`、走 Tailscale 虚拟网卡；

   DNS 也被接管（`100.100.100.100` → 经出口节点解析）。

2. **但「只加一条更具体的国内路由」在这台机器上不成立** —— Tailscale 在启用 exit node 时会同时拉起

   wireguard-windows 的 **killswitch**（WFP 层过滤器：只允许隧道接口 + 回环 + 局域网 + 53 端口出站）。

   更具体的路由确实能命中物理网卡，但包会在 ALE\_AUTH\_CONNECT 层被丢掉。

   本机实测（exit node = `exit-node`，物理上行 = Wi-Fi 2 / 192.0.2.146 /gw 192.0.2.1）：



| 动作（绑定物理源地址 192.0.2.146）      | 结果                  | 说明                                                                          |
| --------------------------- | ------------------- | --------------------------------------------------------------------------- |
| → 223.5.5.5:53              | **OK，31ms**         | 物理链路本身完全可用（走隧道要 294ms）                                                      |
| → 114.114.114.114:53        | **OK，39ms**         | 同上                                                                          |
| → 223.5.5.5:443             | **WSAEACCES 10013** | 被 killswitch 拦，`An attempt was made to access a socket in a way forbidden…` |
| → 223.5.5.5:80              | **WSAEACCES**       | 不止 443                                                                      |
| → 1.1.1.1:443 / 8.8.8.8:443 | **WSAEACCES**       | 海外目标一样被拦                                                                    |

→ 结论：**53 放行、其它端口一律拦，且与目的地无关** —— 拦截是挂在「出站网卡」上的。

所以纯路由脚本一定失败，必须先解决 killswitch。



1. **完整方案 = 两件东西**：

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



```
cd D:\github\tailnetsplit

# 0）刷新国内清单（可选，默认已带 2026-12-19 的快照）
pwsh -File .\tools\update-cn-list.ps1

# 1）看现状（不需要管理员）
pwsh -File .\tailnetsplit.ps1 status
pwsh -File .\tailnetsplit.ps1 verify

# 2）解除 killswitch ——二选一
#    2a. 临时：结束 killswitch 子进程（立即生效，重启/重连后失效）
pwsh -File .\tailnetsplit.ps1 unlock
#    2b. 永久：打补丁重编 Tailscale，然后设机器级环境变量（见 patches\README.md）

# 3）写路由（管理员；脚本会自己弹 UAC）
pwsh -File .\tailnetsplit.ps1 apply

# 4）DNS（可选但强烈建议，见第五节）
pwsh -File .\tailnetsplit.ps1 dns-domestic

# 5）开机常驻守护（管理员）
pwsh -File .\tailnetsplit.ps1 task-install
```

`apply` 完成后 `verify` 的期望输出：



```
  223.5.5.5        国内 · 阿里 DNS            -> Wi-Fi 2 (if 17)        ← 绿灯
  1.1.1.1          海外 · Cloudflare          -> Tailscale (if 47)      ← 黄灯，正常
物理链路自检（源地址 192.0.2.146 -> 223.5.5.5:443）：ok 45ms via 192.0.2.146
```



***

## 四、命令一览



| 命令                             | 需要管理员 | 作用                                                          |
| ------------------------------ | ----- | ----------------------------------------------------------- |
| `status`                       | 否     | 出口节点 / 上行网卡 /killswitch/ 已写路由数 / 清单时间                       |
| `verify`                       | 否     | 按目的地抽样看命中哪块网卡 + 物理链路真实连通性自检                                 |
| `apply`                        | 是     | 按差量写入国内路由（`store=active`，不污染持久路由表）                          |
| `on`                           | 是     | 总开关置 on：清掉 `PAUSED` 标记并写入路由                                 |
| `off`                          | 是     | 总开关置 off：写 `PAUSED` 标记 + 摘除全部国内路由（watch 之后空转，不会偷偷写回）        |
| `panic`                        | 是     | 紧急还原：先停 Tailscale 服务（瞬时回到全网直连），再清路由。见第十二节                   |
| `remove`                       | 是     | 摘掉本工具写入的路由                                                  |
| `watch`                        | 是     | 常驻：网卡 / 网关 /exit node / 清单变化时自动重算（`-IntervalSeconds` 默认 30） |
| `unlock`                       | 是     | 结束 `tailscaled.exe /firewall` 子进程，临时关掉 killswitch，并自检是否成功   |
| `lock`                         | 是     | 重启 Tailscale 服务，恢复 killswitch                               |
| `dns-domestic`                 | 是     | 关闭 Tailscale DNS 接管 + 国内 DNS + NRPT 保住 MagicDNS             |
| `dns-restore`                  | 是     | 回滚上一行                                                       |
| `task-install` / `task-remove` | 是     | 注册 / 删除开机自启的计划任务 `TailnetSplit`（SYSTEM 身份跑 `watch`）         |

通用开关：`-DryRun`（只打印计划）、`-Force`（明知 killswitch 还在也硬写路由）、`-AutoUnlock`（watch 期间发现被拦就自动解锁）、`-UplinkAlias '以太网'`（显式指定走哪块网卡，多网卡选错时用）、`-DnsServers 223.5.5.5,119.29.29.29`（换解析器）。

Runner 用 `pwsh` 或 `powershell` 都行，脚本按 **Windows PowerShell 5.1** 写（`#Requires -Version 5.1`），不需要装 PowerShell 7。

日志：`state\tailnetsplit.log`。



***

## 五、DNS：不做这一步，分流只生效一半

启用 exit node 且 Tailscale 接管 DNS 时，国内域名是被**海外解析器**解析的。本机实测（exit node 在海外）：



| 域名                                                  | 解析结果                            | 归属        |
| --------------------------------------------------- | ------------------------------- | --------- |
| [www.taobao.com](https://www.taobao.com)（耗时 1710ms） | 155.102.176.108                 | 阿里海外边缘    |
| [www.jd.com](https://www.jd.com)                    | 138.113.24.64 / 157.185.156.194 | 腾讯 / 京东海外 |
| [www.bilibili.com](https://www.bilibili.com)        | 148.153.56.162                  | B 站海外     |
| [www.baidu.com](https://www.baidu.com)              | 103.235.47.188                  | 百度海外      |

这些 IP 不在国内清单里，于是「国内站点」会拿到海外 IP，然后被路由到 exit node —— 等于白分流。

`dns-domestic` 的做法：



1. `tailscale set --accept-dns=false`（不再接管系统 DNS）

2. 物理网卡 DNS 设为 `223.5.5.5` + `119.29.29.29`

3. 给 tailnet 后缀（如 `.example-tailnet.ts.net`）加一条 **NRPT 规则 → 100.100.100.100**，保住 MagicDNS

   （实测直接向 100.100.100.100 查询 MagicDNS 是通的）

4. 若第 3 步在关闭接管后失效，脚本会自动撤回 NRPT 规则并提示改用 `100.x` IP 访问 tailnet 设备

代价：tailnet 内按主机名访问依赖 NRPT 是否继续生效；失效时用 IP。



***

## 六、与「关掉 exit node + gost + TUN 规则分流」的取舍

你在 2026-03-02 的优化记录里选过后者（`dm` 上跑 gost，Windows 端 v2rayN TUN + 绕过大陆）。两条路都成立，但代价不同：



|                 | 本方案（补丁 + 路由）                               | 关 exit node + gost + TUN          |
| --------------- | ------------------------------------------ | --------------------------------- |
| 保持 exit node 语义 | ✅ 是，海外流量照旧走出口节点                            | ❌ 没了，改成代理链                        |
| 组件数             | 0 个新进程（脚本 + 计划任务）                          | +2（gost 服务、本地 TUN 客户端）            |
| 分流粒度            | 按 **IP 段**（国家 / 地区级）                       | 按 **域名 / IP / 进程**，可 geosite 精细控制 |
| DNS 分流          | 需 `dns-domestic` 这一步，粒度较粗                  | 规则引擎一体化处理                         |
| 代价              | 要自己编译 Tailscale，版本升级要重新打补丁；killswitch 保护消失 | 多一层 TUN 驱动，多两个常驻进程                |
| 维护风险            | 补丁与上游 `router_windows.go` 冲突               | 规则库 / 内核升级                        |

判断标准很简单：**只要「国内别绕美国」→ 本方案；要按域名精细分流、多出口策略 → 走代理方案。**



***

## 七、实现要点



* **只写差量**：`apply` 先读现有路由表，只补缺失项；重复执行无副作用。

* **不污染持久路由表**：全部用 `store=active`（易失）。重启 / 换网后由 `watch` 重算，避免「家里写的网关，带到公司后全黑」。

* **批量写入**：6115 条前缀拼成一个 netsh 脚本一次执行（`netsh -f`），不逐条起进程。

* **成败以路由表复检为准**，不解析 netsh 输出（输出是本地化的）。

* **上行识别**：取「有默认路由 + 硬件网卡 + 非 Tailscale / 非 vEthernet / 非 Loopback」中总度量最小者；IPv4/IPv6 各自判断。

* **路由清单与会话无关**：`data/cn-v4.txt`、`data/cn-v6.txt` 由 APNIC / 社区清单合并去重后压缩而成（IPv4 覆盖 285,659,136 个地址，与上游逐字节一致）。

## 八、目录



```
tailnetsplit.ps1            主脚本（status/apply/remove/watch/verify/unlock/lock/dns-*/task-*）
tools\update-cn-list.ps1    刷新并压缩国内 CIDR（无第三方依赖，IPv4/IPv6 共用 BigInteger 实现）
data\cn-v4.txt              4288 条（IPv4）
data\cn-v6.txt              1827 条（IPv6）
data\meta.json              清单来源 / 生成时间 / 条数
patches\*.patch             Tailscale 补丁（关 killswitch）
state\                      运行状态、日志（已在 .gitignore）
```

## 九、已知限制



1. **Tailscale 升级会覆盖补丁**：升级后 `verify` 会重新变红，重打补丁即可。

2. **物理链路没有 IPv6 时**，国内 IPv6 目的地仍会走 exit node（此时建议直接关掉网卡 IPv6，或忽略）。

3. **killswitch 关闭后不再防泄漏**：出口节点断线时，海外流量会… 仍走隧道（路由还在），但若隧道整体掉了，部分应用可能直连本地网络。这是分流的必然代价。

4. **6k 条路由是常态**，Windows 路由表按前缀树查找，性能影响可忽略；但 `route print` 会变长。

5. 名单是**国家级 IPv4/IPv6 段**，不含「国内 CDN 的海外边缘」这类跨域场景 —— 那种情况最终仍取决于 DNS（见第五节）。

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

## 十一、验证状态（诚实版）



| 环节                                     | 状态                                                                                                   |
| -------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| exit node 吃全部流量（0/0 + ::/0 + DNS）      | ✅ 实测确认                                                                                               |
| 物理链路本身可用（绑定源地址 53 端口直连 31ms）           | ✅ 实测确认                                                                                               |
| killswitch 按网卡拦截非 53 端口（含海外目标）         | ✅ 实测确认（10013）                                                                                        |
| 补丁 `git apply --check` 通过、`gofmt` 语法通过 | ✅ 确认                                                                                                 |
| 补丁的完整编译                                | ⚠️ 本机 go 1.27.5 与该提交的 `go-json-experiment` 依赖不匹配（`undefined: json.SkipFunc`，与本补丁无关），需用你平时构建该分支的工具链验证 |
| `apply` 实际写入路由                         | ✅ 已提权实测：IPv4 4288/4288、IPv6 1827/1827 全部生效，0 失败（全量核对）                                             |
| `remove` 摘除路由                           | ✅ 已实测：6115 条全部摘除，路由表回到 72/47                                                              |
| 双引擎跑通（pwsh 7.6.4 + Windows PowerShell 5.1） | ✅ `status` / `verify` / `apply -DryRun` / `off -DryRun` / `panic -DryRun` / `on -DryRun` 全部实跑 |
| 多网卡 / 无 IPv6 / 有 Clash-TUN 的机器         | ⚠️ 逻辑上已覆盖（第四节、第十三节），但只在一台 Win11 测试机上验证过，别人机器首次请先 `status` 看选中的网卡            |

跑完 `apply` 后，用 `verify` 的三条判据自证：国内 IP → 物理网卡、海外 IP → Tailscale、物理链路自检 `ok`。

## 十二、总开关：出问题怎么一秒还原

有三个粒度，按「恢复速度」排序：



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



| 顺序 | 判据                                         | 解决什么                                             |
| -- | ------------------------------------------ | ------------------------------------------------ |
| 1  | `-UplinkAlias` 显式指定                       | 上面全猜错时的人工兜底（名字同 `Get-NetAdapter` 的 Name）         |
| 2  | `Get-NetAdapter -Physical` 的物理网卡集合（5 分钟缓存） | 排除 Clash/mihomo、WireGuard/Wintun、Hyper-V、VMware 这些伪装成网卡的隧道 |
| 3  | 名称/描述关键字排除 + `NetworkInterfaceType = Tunnel` | 老系统没有 NetAdapter 模块时退化用它                          |
| 4  | 必须「有该族网关」且网关不是 `198.18.x`/`198.19.x`      | 假网关（TUN 的默认路由）写进去只会黑洞                           |

然后在该族里按 `InterfaceMetric` 取最小的一条 —— 也就是系统自己会选的那条。

各种机器的具体情况：



| 场景                        | 结果                                                       |
| ------------------------- | -------------------------------------------------------- |
| 有线 + 无线都在用（本机）            | 按度量值选（有线的度量通常更小）；插拔网线时 `watch` 30 秒内自动重算               |
| 只有有线 / 只有无线               | 正常，选到唯一那条                                                |
| 几块物理网卡（双口主板、USB 网卡）       | 度量最小的胜出；想固定就 `-UplinkAlias`                              |
| 装着 Clash / v2rayN / WireGuard | 它们的 TUN 会被第 2、3、4 层拦下；不会把 4000+ 条路由写进假网卡                  |
| 没有 IPv6（或运营商不给）           | `Get-Uplink IPv6` 返回空，只写 IPv4 部分，不报错                     |
| 只有 Windows PowerShell 5.1  | 已验证可跑（`status`/`apply -DryRun`/`off -DryRun` 双引擎实跑过）     |
| 网卡被改名（`Wi-Fi 2` → `WLAN`） | `state.json` 里的旧网卡名失效时，`remove`/`off` 会退回「当前上行」再匹配一遍，仍能摘干净 |
| 开机早期还没有网络                 | `watch` 记一条日志后空转等待，不刷错误                                  |

`apply` 前还会做两个合理性检查（只告警不阻止）：该网卡上确实存在 IPv4 默认路由；网关 ping 得通。任一条不过，先把 `off` 记在手边。

已知的不可泛化点（诚实说明）：**IPv6 的 `fe80::` 链路本地下一跳**依赖 `netsh interface ipv6 ... nexthop=` 时按接口解析，各版本行为一致；但如果对方机器上同一个前缀已有 VPN 下发的路由，本工具写的是同前缀的另一条（不同接口），Windows 会按度量挑 —— 想强制走本地就调小该接口度量，或把 VPN 路由的度量放大。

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
2. `state\`（运行状态、日志、`PAUSED` 标记）与 `*.log` 在 `.gitignore` 里，不入库 —— 里面的网卡名/IP 是本机私货。
3. 仓库里的内网地址是**脱敏后的占位值**：网段用 RFC 5737 文档地址（`192.0.2.0/24`）、tailnet 用 `example-tailnet.ts.net`、出口节点用 `exit-node`。照着数字抄不会通，但结论和判断依据不受影响。`verify` 里的出口节点 IP 是运行时从 `tailscale status --json` 取的，代码里没有写死。

许可证：MIT（见 `LICENSE`）。

`data\` 两个清单（约 105KB）是随仓库走的，克隆下来直接能 `apply`，不必先联网拉清单；想更新就 `tools\update-cn-list.ps1` 再提交。

***

## 十五、性能实测（提权实跑，2026-12-19）

数据面**零开销**：脚本不在转发路径上，没有 TUN、没有用户态进程、没有包改写。写完路由就退出，转发由 Windows 路由表完成。国内目的地反而更快（31ms 直连 vs 294ms 经 exit node）。

控制面与一次性代价（同一天在同一台机器上测）：

| 项目 | 数字 | 备注 |
| --- | --- | --- |
| `apply` 总耗时 | **49.3s** | 6115 条：整表读 18.4s + netsh 21.0s + 前置检查/启动 |
| `remove` 总耗时 | **47–58s** | 6115 条 netsh delete，约 7ms/条 |
| netsh 单条路由 | ~7ms | 加/删都一样，这是硬成本 |
| 整表 `Get-NetRoute` | 0.33s（72 条）→ **9.4s**（4360 条） | 膨胀 28 倍；IPv6 0.26s → 9.1s |
| 单次 `Find-NetRoute` | **540ms**（大表） | 这就是不能拿它做抽样的原因 |
| `watch` 稳态 | 180s 内 CPU **3.19s（1.77% 单核）** | 每 30s 一轮：两次 `tailscale` 子进程 ~240ms + 网卡枚举 |
| `watch` 内存 | 工作集 **183MB**，峰值 187MB | PowerShell 持有 6k 路由对象的代价 |

三个由此得出的设计决定：

1. **`watch` 轮询不读整表**。用 .NET `NetworkInterface` 枚举（毫秒级），整表只在 `apply`/`status` 读 —— 否则每轮 9.4s，直接失去意义。
2. **写入后的校验不抽样，而是全量核对**。原来抽 25 + 10 条 `Find-NetRoute`，大表下要 ~19s；改成「读一次整表 + 全部 6115 条比对」也是 18.4s，但覆盖面从 35 条变成全量。
3. **失败要退避**。实测发现：killswitch 没解除时，`watch` 每轮都会尝试写路由并失败，10s 间隔下 CPU 跑到 7.5% 单核，日志每轮刷 5 行 ERROR。现在改成指数退避（10s → 20s → 40s …封顶 5 分钟）+ 单行错误，恢复后自动清零。

同一天实测暴露并修掉的两个 bug（都不是理论推导出来的，是跑出来的）：

- **`remove` 在有路由时直接抛异常**，一条都摘不掉。原因：`('{0}|{1}' -f [int]$r.ifIndex, (Format-NextHop $r.NextHop))` 这种写法放在方法实参或下标里时，逗号被解析成参数分隔符，`-f` 只拿到一个参数。之前的 `-DryRun` 因为表里恰好没有这些路由、短路求值跳过了这一句，把 bug 藏住了。
- **`watch` 的失败重试没有上限**（见上面第 3 条）。

想自己复核：`apply` 后立刻 `Measure-Command { Get-NetRoute -AddressFamily IPv4 }`，能直接看到 0.3s → 9s 的落差。