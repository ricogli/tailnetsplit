# Tailscale 补丁：exit node 时不再安装 killswitch

`tailscale-allow-non-default-routes.patch` 只改一处：`wgengine/router/osrouter/router_windows.go`
里 `ft.wantKillswitch` 的判定加一个环境变量开关。

## 为什么必须打这个补丁

Tailscale 在 Windows 上启用 exit node（存在默认路由）时，会以 `tailscaled.exe /firewall <tunGUID>`
子进程装上 wireguard-windows 的 killswitch：在 WFP 的 `ALE_AUTH_CONNECT` 层拦截**一切非 Tailscale 接口**
的出站（只放行隧道、回环、局域网和 53 端口）。

因此「给国内网段加一条更具体的路由指到物理网关」在数据面上不成立：路由命中了 Wi-Fi，
包在 WFP 层被丢，应用收到 `WSAEACCES 10013`。本机实测见 [`docs/measurements.md`](../docs/measurements.md)。

补丁把 killswitch 变成可关闭；路由优先级（最长前缀匹配）本来就没问题。

## 应用

```powershell
cd D:\github\tailscale            # 你的 tailscale 源码树
git apply D:\github\tailnetsplit\patches\tailscale-allow-non-default-routes.patch
go build ./wgengine/router/osrouter/     # 先确认能编译
```

然后按你原来的构建脚本重编 Windows 三个产物（`tailscaled.exe` / `tailscale.exe` / `tailscale-ipn.exe`），
替换 `C:\Program Files\Tailscale\` 下同名文件（先停服务）。

## 打开开关（机器级环境变量）

```powershell
[Environment]::SetEnvironmentVariable('TS_ALLOW_NON_DEFAULT_ROUTES','1','Machine')
Restart-Service Tailscale
```

Windows 服务启动时会继承机器级环境变量，所以设完重启服务即生效。想验证：

```powershell
cd D:\github\tailnetsplit
pwsh -File .\tailnetsplit.ps1 verify      # 物理链路自检应为 ok
```

## 关闭开关

```powershell
[Environment]::SetEnvironmentVariable('TS_ALLOW_NON_DEFAULT_ROUTES',$null,'Machine')
Restart-Service Tailscale
```

## 说明

- 补丁不改默认行为：不设环境变量时，killswitch 行为与上游完全一致。
- 上游若重构 `firewallTweaker.set`，补丁会冲突 —— 冲突时只需把那一行改成
  `hasDefaultRoute(routes) && !envknob.Bool("TS_ALLOW_NON_DEFAULT_ROUTES")` 并 import `tailscale.com/envknob`。
- 关掉 killswitch 就失去了「出口节点断开时防止流量泄漏」的保护，这是分流的必然代价。
