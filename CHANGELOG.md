# CHANGELOG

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

作者：豆包（AI）与 Rico
