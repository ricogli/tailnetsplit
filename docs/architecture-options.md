# 架构选型对比：是否迁移为单二进制守护进程

> 记录时间：2026-12-20  
> 背景：当前 `tailnetsplit` 已通过 `tailnetsplit.ps1` + `lib/TsRouteApi.cs`（IP Helper API v2）把端到端 `apply` 压到 **2.7s**、`remove` 压到 **1.2s**（稳态 DLL 已缓存），并已修复第二轮 review 指出的 Bug 与 `-DryRun` 安全问题（见 [measurements.md](measurements.md) 的 4.6）。本文保留后续演进的技术路线对比，供未来需要重构或分发给他人时参考。

## 1. 四种路线对比

> 注：Go 或 C# NativeAOT 的**独立单二进制**通常为 **2～6 MB**（不是几十 KB）；只有依赖系统 .NET 运行时的框架依赖 C# 程序，或纯 C / Rust 才能压到几十 KB。

| 维度 | 现状：PS + `TsRouteApi.cs` | C#（.NET 依赖 / NativeAOT） | Go 独立二进制（推荐重构目标） | 直接合进 Tailscale 补丁 |
| :--- | :--- | :--- | :--- | :--- |
| **产物体积** | ~100KB 脚本 + 缓存 DLL | 依赖运行时：~100KB<br>NativeAOT：~3–6 MB | **~3–5 MB**（零外部依赖） | **0 额外文件** |
| **运行时依赖** | 系统自带 PS 5.1 / 7（存在 CLR 差异） | 依赖版需装 .NET；AOT 零依赖 | **零依赖**，单 `.exe` 拷走就跑 | 复用 Tailscale 服务 |
| **常驻内存（`watch`）** | **~183 MB**（PS 持有对象） | ~15–30 MB | **~5–15 MB** | **~0 MB 增量** |
| **网络变化感知** | 每 30s 轮询（有滞后、有子进程开销） | 可接 `NotifyIpInterfaceChange` 事件 | 可接 `NotifyIpInterfaceChange` **毫秒级事件驱动** | 直接挂 `netmon` 回调（**最原生**） |
| **6115 条读写速度** | 写 1.5s / 删 0.85s / 读 0.06s<br>端到端 `apply` **2.7s** / `remove` **1.2s** | 基本同左（~1–2s） | 基本同左（~1–2s） | 可复用现有逻辑，**~1s** |
| **PS 5.1 / 7 / UAC 坑** | 有（需持续关注双版本兼容） | 无 | **无**（自带标准库与 Win32 API） | **无** |
| **开机自启 / 守护** | 计划任务跑 `powershell`/`pwsh` | 计划任务或 Windows Service | 原生注册 **Windows Service** 或计划任务 | 跟着 `tailscaled` 一起起停 |
| **修改与审阅成本** | **最低**（改 `.ps1` 即生效，无需编译） | 中（需 .NET SDK + VS Build Tools） | 低–中（Go 工具链即可构建） | 高（跟上游 Tailscale 升级易冲突） |
| **杀软误报风险** | 低（脚本明文透明，仅 DLL 缓存偶发） | 低–中 | 中（未签名的 Go 小程序偶尔被误报） | **无**（随自编译 Tailscale） |
| **与 Tailscale 升级的耦合** | 低（独立仓库，`unlock` 方案免重编） | 低（独立仓库） | 低（独立仓库，方便分发） | **高**（每次升级需重打补丁并重编） |

## 2. 当前决策倾向

1. **不长期维护 Tailscale 源码补丁**：每次 Tailscale 升级都要重打补丁、处理依赖与工具链匹配、替换签名二进制并防止自动更新覆盖，对个人日常使用性价比偏低。优先使用官方 Tailscale + `unlock` / `watch -AutoUnlock`；`patches/` 仅作备选参考。
2. **短期保持现状（PS + `TsRouteApi.cs`）**：性能已不是瓶颈（`apply` 2.7s / `remove` 1.2s / 幂等复跑 1.2s），改起来透明，无需维护编译产物。
3. **何时值得迁移到 Go 单二进制**：
   - 需要发给别人开箱即用，不想处理 PS 5.1 / 7 与执行策略差异；
   - 在意 `watch` 常驻内存（~183 MB → ~5–15 MB）；
   - 希望把 30s 轮询升级为 `NotifyIpInterfaceChange` 事件驱动，实现换网秒级自动重算；
   - 可顺带 `go:embed` 内嵌国内 CIDR 清单，并原生注册为 Windows Service。

## 3. 若未来迁移到 Go 的最小闭环范围

- 路由层：通过 `golang.org/x/sys/windows` 直接调 `iphlpapi.dll` 的 `CreateIpForwardEntry2` / `DeleteIpForwardEntry2` / `GetIpForwardTable2` / `GetBestRoute2`（复用 `lib/TsRouteApi.cs` 已验证过的 3 个坑：`Metric=0`、IPv6 link-local `ScopeId`、删除使用表内原始行）；
- 事件层：`NotifyIpInterfaceChange` / `NotifyRouteChange2` 替代定时轮询；
- 守护层：支持 Windows Service（或继续沿用计划任务）+ `PAUSED` 状态文件；
- Killswitch 处理：保留 `unlock` / `-AutoUnlock`（检测并结束 `tailscaled.exe /firewall` 子进程）。
