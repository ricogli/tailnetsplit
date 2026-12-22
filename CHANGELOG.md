# CHANGELOG

## v1.1.0 — 2026-12-22

**微信系补充网段改为显式开关（默认关闭）**

行为变更：本工具的主体是「国家级 CN 段」分流，微信/公众号补充清单是针对某个 App 的域名解析快照，会过期、也带个人取舍，不该在用户不知情时默认塞进主清单。因此：

- **新增 `-IncludeWechat`（默认关闭）**：`Get-CnPrefixes` 回归纯 `cn-v4.txt` / `cn-v6.txt`，只有显式启用才叠加 `wechat-extra-v4.txt` / `-v6.txt`。
- **开关持久化**：取舍记进 `state.json` 的 `includeWechat`，之后 `setup` / `apply` / `watch` 不带开关都沿用上次的选择（`off` / `remove` 也保留这一项）。`task-install` **刻意不把开关写进任务参数** —— 参数与 `state.json` 会变成两个真相源：任务里写着 `-IncludeWechat` 的话，用户之后 `apply -IncludeWechat:$false` 也压不住（`watch` 每轮按参数走，重启后又被拉回开启）。统一读 `state.json` 后，切换开关下一个巡检周期即生效，不必重装任务。
- **提权不丢开关**：`Assert-Admin` 拉起提权进程时透传显式开关（`-IncludeWechat` / `-IncludeWechat:$false`）。旧实现漏传，非管理员终端敲的开关在 UAC 之后静默失效，退回 `state.json` 里的旧值。
- **关掉就必须摘干净**：`apply` 新增「补充网段收窄」清理 —— 按 `state.json` 上一轮记录的 `extra4`/`extra6`，摘掉已经不在当前清单里的路由（开关关掉、或清单刷新变小都属这一类）。不清理的话会静默留在表里，`off` 也只能靠旧记录兜底。
- **`off` / `remove` 保留开关偏好**：清空 `uplink4/uplink6/appliedAt/extra*`，但写回 `includeWechat` 一项 —— 它是配置不是运行时状态，删了就得每次重新敲。
- **`status` 单独一行**：`微信补充网段 : 未启用（清单就绪：v4 22 / v6 3 条）` 或 `已启用（v4 22/22、v6 3/3 条已生效）`，不再混进 CN 路由数。
- **`verify` 第 4 节按开关执行**：未启用只打一行提示（不再用红字冒充故障），启用才跑「微信进程真实连接」断言；第 5 节判定里也单独列一行 `路由 微信补充 N/M`。
- **指纹带上开关**：`New-StateSignature` 末位加入开关状态，切换开关本身也会让 `watch` 重算；未启用时不再把补充清单的 mtime 算进指纹（换了个用不到的文件不该触发重算）。

实测（同一台机器，同一上行）：

| 场景 | 结果 |
|---|---|
| 默认模式 `apply`（此前开着，表里留着 22 条） | `补充网段收窄（IPv4）：摘掉 22 条`、`（IPv6）：摘掉 3 条` → IPv4 4288/4288、IPv6 1827/1827 |
| `apply -IncludeWechat` | 待写 22/3 条 → IPv4 4310/4310、IPv6 1830/1830，日志尾注「微信补充：已启用」 |
| 紧接着不带开关 `apply` | `路由已是最新，无需变更`（沿用上次选择，未回落成关闭） |
| `status -IncludeWechat`（state 里是关） | 显示「已启用（v4 0/22…）」，且 state 未被改动 —— 显式开关优先、`status` 只读 |
| `apply -IncludeWechat:$false` | 摘掉 22+3 条 → 4288/1827，尾注「微信补充：未启用」 |
| `off` | 删除 4288/1827 条；`state.json` 只剩 `{ includeWechat: false, clearedAt: … }`；`status` 显示 `0/4288` 与「微信补充网段：未启用」 |
| `on` | 4288/1827 全量恢复，仍是未启用口径 |
| 未启用时 `verify -NoProbe` | 第 4 节只打「未启用（默认）…不报结论」，无红字 |
| 启用时 `verify -NoProbe` | 4 条微信连接 / 4 个对端全走物理，113 个解析地址全走物理 |
| 非管理员 `apply -IncludeWechat`（走 UAC 提权） | 提权子进程写进 22+3 条 → 4310/1830，`state.includeWechat=true`（修复前会静默退回关闭） |
| 非管理员 `apply -IncludeWechat:$false` | 摘掉 22+3 条 → 4288/1827，`state.includeWechat=false`；`43.130.30.1`、`203.205.232.1` 回到 Tailscale 网卡 |
| 重跑 `task-install` 后回读任务 XML | 参数无 `-IncludeWechat`，`-UplinkAlias` / `-AutoUnlock` 照旧 |

## v1.0.2 — 2026-12-21

**换网络后路由改不动 / 没有 IPv6 的网络打死 watch**

- `apply`：上行 `(IfIndex, NextHop)` 与上一轮不同时，先按 `state.json` 记录的旧上行 `DeleteMany` 全量摘除再写。`CreateIpForwardEntry2` 对「同前缀 + 同网卡、只是下一跳不同」返回 `5010` 且**不会改写**，旧实现只把它计入「重复」，于是换 Wi-Fi / 换酒店之后 `apply` 一直显示 `0/N` 条生效，而旧路由全指着已经失效的网关，流量静默回落到 exit node。
- `apply`：清理旧上行的前提从「新旧都存在」改成「旧上行存在即可」。上行消失时也必须摘 —— 典型场景是从有 IPv6 的网络换到没有 IPv6 的网络；而 `$all6` 在没有 IPv6 上行时是空数组，按原逻辑会被 `Count -eq 0` 直接跳过，得在这一处现取清单。
- `apply`：把「路由已是最新，无需变更」的早退移到清理之后，并用 `$stale` 标记。否则「只有删除、没有新增」的那一轮永远走不到清理段（实测 `state.json` 里的旧 `uplink6` 会一直留着）。
- `watch`：没有 IPv6 网关时只降级处理 IPv4，不再 `throw`。旧实现一抛错整个循环就炸，指数退避到 300 秒，**连 IPv4 分流一起停摆**。
- `Get-Uplink` 恢复纯查询、不写日志；「没有 IPv6 网关」的提示改由 `watch` 用 `$noV6Logged` 按状态变化打一次（30 秒巡检下旧实现稳定每分钟两行，日志被刷满）。
- `status`：国内路由段新增「N 条存在但下一跳过期」提示，并直接给出「换过网络的话，跑一次 apply 会先摘旧的再写」。
- 实测（换网现场）：`apply` 摘掉 4310 条旧路由 → 写入 4310 条 → 全量核对 4310/4310，1.4 秒；`watch` 重启后 90 秒内只有一条 IPv6 提示（此前每 30 秒一条）；`Find-NetRoute` 对 `223.5.5.5`、`119.29.29.29`、微信接入段均命中物理网卡。
- 运维注意：常驻 `watch` 是长驻解释器进程，**改完脚本必须重启任务**。`Restart-ScheduledTask` 在实测环境里不会替换已运行的解释器进程（`LastRunTime` 不变、旧 PID 仍在），要先结束 watch 进程再 `Start-ScheduledTask`，否则跑的还是内存里的旧代码。

## v1.0.1 — 2026-12-20

**微信系直连（修上一版的空清单）**

- `data/wechat-domains.txt`：域名清单独立成文件，生成器与 `verify` 共用，避免两处漂移；补上消息长连接本体 `long/short/szlong/szshort/dns.weixin.qq.com`、图床 `mmbiz.qpic.cn` / `mmbiz.qlogo.cn` / `wx.qlogo.cn`、`wxapp.tc.qq.com`。
- `tools/update-wechat-extra.ps1`：同时产出 IPv4 `/24` 与 IPv6 `/32`；IPv6 不能用 `/64` —— 实测同一进程会在同一大块内换不同 `/64`。
- `data/wechat-extra-v4.txt`：0 条 → **22 条**（含 `43.129.254/255`、`43.130.30`、`43.155.124`）；新增 `data/wechat-extra-v6.txt`：3 条 `/32`。
- `apply` 把写入的补充网段记进 `state.json`，`off` 按旧记录一并摘除 —— 修掉「清单刷新变小后残留路由、`off` 也摘不掉」。
- `verify` 微信断言改以**微信进程真实 TCP 连接**为主判据（含 IPv6），DNS 采样降为辅助；空清单、微信未运行分别提示，不再用红字冒充故障。
- `verify`：国内探针改为 `ip.3322.net` 优先（`myip.ipip.net` 实测解析到境外节点），并在两个方向出口相同时先判定「探针本身是否走了 exit node」，不再误报「exit node 没接管」。
- 实测：`apply` 后 4310/4310 IPv4、1830/1830 IPv6 生效；重启微信后 8 条连接、7 个对端**全部走物理网卡**；`mp.weixin.qq.com` 直连 200 / 603 ms。

## v1.0.0 — 2026-12-20

首个公开版本。

**功能**

| 命令 | 作用 |
|---|---|
| `setup` / `apply` | 把 4288 条 IPv4 + 1827 条 IPv6 国内前缀写成「更具体前缀 + 物理网关」路由；6115 条 1.52 秒（IP Helper API v2） |
| `verify` | 分别验证国内 / 海外两个方向的实际公网出口 |
| `watch` | 网卡、网关、exit node、清单变化时自动重算（默认 30 秒巡检） |
| `task-install` / `task-remove` | SYSTEM 身份开机常驻，自动锁定当前上行网卡 |
| `unlock` / `lock` | 临时结束 / 恢复 wireguard-windows 的 killswitch 子进程 |
| `off` / `remove` / `panic` | 三种还原路径：暂停、摘路由、停服务 |
| `dns-domestic` / `dns-restore` | 可选：133 条国内域名后缀 NRPT（有 `223.5.5.5` 单点风险，默认不启用） |
| `help` | 按场景分组的用法说明 |

**已知取舍**

- DNS 默认不分域：国内域名解析到海外边缘，站点仍经 exit node 访问，慢但不会挂。
- SYSTEM 计划任务在普通权限下 `Get-ScheduledTask` 查不到（任务安全描述符只含 SYSTEM / Administrators），`status` 以任务文件是否落盘为准。
