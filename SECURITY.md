# 安全说明

## 这个工具做了什么

`tailnetsplit.ps1` 是一个本地脚本，会：

- 以管理员权限写系统路由表（IPv4 / IPv6，约 6115 条）
- 结束 `tailscaled.exe /firewall` 子进程（`-Action unlock`），即临时关闭 wireguard-windows 的 killswitch
- 以 SYSTEM 身份注册开机运行的计划任务（`-Action task-install`）
- 可选：写 DNS 客户端 NRPT 规则（`-Action dns-domestic`）

它**没有**服务端，不上传任何数据，也不在运行时联网拉清单 —— `data/` 里的 CIDR 随仓库分发。

## 风险

| 场景 | 影响 |
|---|---|
| 解除 killswitch 期间 | 流量可以绕过隧道，这正是分流目的。在公共 Wi-Fi 上，大陆流量与未开 VPN 时暴露面相同 |
| 计划任务以 SYSTEM 运行 | 脚本被替换 = SYSTEM 权限被执行。只从本仓库拉取，升级前核对 commit |
| `-Action dns-domestic` | 命中规则后 Windows **不会回退**到默认 DNS；`223.5.5.5` 不可达时单次查询卡 16.6 秒 |

## 报告安全问题

不要开公开 issue。用 GitHub 的 Private vulnerability reporting：

<https://github.com/ricogli/tailnetsplit/security/advisories/new>

或者直接在本仓库 owner 的 GitHub 主页找联系方式。
