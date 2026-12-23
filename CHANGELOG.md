# CHANGELOG

## v1.2.5 — 2026-12-23

**新增 `-IncludePhoneLink`：把 Phone Link（手机连接）的微软云端网段做成与 `-IncludeWechat` 完全对称的默认关闭开关**

起因是一次实测：开着 exit node 时 Phone Link 一直显示 `Disconnected`，即使手机与电脑在同一个 Wi-Fi、手机端 Tailscale 也把 `Link to Windows` / `Link to Windows Service` 排出了隧道。逐项排除了「Tailscale 禁了局域网」（`ExitNodeAllowLANAccess` 本来就是 `true`）、「Windows 网络位置是 `Public`」（改成 `Private` 后只有缩略图能拉到，状态仍是 `Disconnected`），最后抓 `CrossDeviceService` 的真实 TCP 连接才发现根因：**它根本不走局域网，它走 Tailscale 虚拟网卡去连微软云端**（实测对端落在 `20.189.170.0/24`、`13.107.6.0/24` 两个 Azure 公共段；绑定物理网卡直连这两个段是通的）。所以在手机端怎么排除局域网流量都不会有效果 —— 被绕的不是局域网流量。

这两段属微软 / Azure 公共网段，同段里可能还跑着别的微软服务，而且清单是连接快照（微软换段就过期），因此**刻意不并入主 `cn-v4` / `cn-v6`，只做默认关闭的显式开关**，机制、优先级、持久化、记账全部沿用微信系那一套，没有第二套实现。

- **开关与优先级**：`[switch]$IncludePhoneLink`（默认关）。用 `$PSBoundParameters.ContainsKey` 区分「没传 / 显式开 / 显式 `:$false`」，优先级为 **显式参数 > `state.json` 的 `includePhoneLink` > 默认关闭**，与 `Test-IncludeWechat` 同构（`Test-IncludePhoneLink`）。
- **提权不丢开关**：`Assert-Admin` 透传 `-IncludePhoneLink` / `-IncludePhoneLink:$false`。
- **`task-install` 仍刻意不固化开关**：参数与 `state.json` 只留一个真相源，切完开关下一个巡检周期生效，不必重装任务。
- **`off` / `remove` 保留偏好**：`state.json` 只留 `{ includeWechat, includePhoneLink, clearedAt }`。
- **数据文件**：`data/phonelink-extra-v4.txt`（初始两条实测段 + 公共段共享风险注释）、`data/phonelink-extra-v6.txt`（空模板 + 说明；目前抓到的连接全是 IPv4）。
- **采样脚本** `tools/update-phonelink-extra.ps1`：扫 `PhoneExperienceHost` / `CrossDeviceService` / `YourPhoneAppProxyHost` 的 Established TCP 连接，排除内网（含 `100.64/10`、`10/8`、`172.16/12`、`192.168/16`、`127/8`、`169.254/16`、`::1`、`fe80::/10`、`fc00::/7`）与已被 `cn-v4` / `cn-v6` 覆盖的对端，IPv4 取 `/24`、IPv6 取 `/32`；**默认增量合并**（`-Replace` 才全量重采）；无进程时不动文件；输出 UTF-8 BOM + LF。
- **路由写入与摘除**：`Get-CnPrefixes` 增加 `-IncludePhoneLink`；`state.json` 用 `phoneLinkExtra4` / `phoneLinkExtra6` **单独记账**（与 `extra4` / `extra6` 分开），所以关掉一个开关只摘自己那批。补充网段收窄改按来源循环（日志形如 `补充网段收窄（IPv4 / Phone Link）：摘掉 N 条…`），上行切换、R3（exit node 关闭自动摘除）、`off` / `remove` 都把两个来源的并集算进去。
- **指纹**：`New-StateSignature` 末尾补 `includePhoneLink`；未启用时不计两个 phonelink 文件的 mtime。
- **`status`**：新增一行 `Phone Link 补充网段` —— 未启用显示 `未启用（清单就绪：v4 N / v6 M 条；setup -IncludePhoneLink 才并入）`，启用显示 `已启用（v4 x/N、v6 y/M 条已生效）`，暂停态显示 `已随暂停摘除`。两个来源共用同一段渲染（`Format-Cell` 按显示宽度补到 15 列，其余行的冒号因此仍对齐）。
- **`verify`**：第 4 节改名「补充网段专项断言（微信 / Phone Link，按开关执行）」，未启用只打灰字、不报红；新增 4.3 Phone Link 断言，除「路由是否命中物理网卡」外还看**连接本端地址** —— 路由已改对、但连接是改之前建立的（本端仍绑在 `100.64.x`），单独计为「分流前建立的旧连接」，不再把「现在为什么还 Disconnected」藏起来。第 5 节覆盖对账把补充段与主 CN 段分开计数（`补充段 N 条，命中 x，被抢 y`），`-Strict` 仍按总数判。
- **`help` / README / docs** 同步；顺带修掉 `tailnetsplit.ps1` 里「README 五、可选扩展：微信系直连」的失效旧序号引用，与 `docs/internals.md` 顶部「第六、七、九、十三节」的同类问题；`help` 里 `-UplinkAlias` 的示例从本机网卡名换成 `"以太网"`（脱敏，与 README 一致）。
- **版本号**：`$script:Version` 由 `1.2.3` 补齐到 `1.2.5`（v1.2.4 那轮只改文档，漏改版本号）。
- **既有示例脱敏**：`CHANGELOG` / `README` / `docs` 里遗留的真实网卡名与 tailnet 域名统一换成占位（`以太网` / `exit-node`），共 12 处；日志样例沿用 RFC 5737 占位值。

**实测（全程 exit node 保持开启，没有为了排查关掉它）**

| 场景 | 结果 |
| --- | --- |
| 默认（未启用 `-IncludePhoneLink`） | `status` 显示「未启用（清单就绪：v4 2 / v6 0 条…）」；`verify -NoProbe` 第 4 节 Phone Link 只一行灰字，无红字；路由表无 `20.189.170.0/24` / `13.107.6.0/24` 条目 |
| 非管理员 `setup -IncludePhoneLink`（走 UAC） | 提权进程写进 2 条 → IPv4 4312/4312、IPv6 1830/1830；`state.includePhoneLink=true`、`phoneLinkExtra4` 两条；`Find-NetRoute` 对 `20.189.170.20` / `13.107.6.158` 命中物理网卡 |
| 同上，`verify -NoProbe` 4.3 | 首次：2 条连接里 1 条走物理、1 条为「分流前建立的旧连接（本端 100.64.x）」；60 秒后两条都已从物理网卡源地址重建 |
| 与 `-IncludeWechat` 互不干扰 | 开着 Phone Link 时 `apply -IncludeWechat:$false` → IPv4 4290、IPv6 1827，只摘微信 22+3，Phone Link 两条仍在；反向只开 Phone Link（微信关）→ 4290，`extra4` 仍为 0 |
| 非管理员 `setup -IncludePhoneLink:$false` | 摘掉 2 条 → IPv4 4288、IPv6 1827，`20.189.170.20`、`13.107.6.158` 回到 Tailscale 接口（if 33） |
| 生成器 | 增量：2 条（采样 1、新增 0）；`-Replace`：1 条（只留本次采样段）；产物 UTF-8 BOM + LF |
| 质量门 | `tailnetsplit.ps1` 与 `tools/update-phonelink-extra.ps1` 在 PS 5.1 / pwsh 7 解析 0 错误；`.ps1` 带 BOM、`.md` 无 BOM；Markdown 链接 0 断链 |

**Phone Link 是否真的变回 `Connected`**：网络侧证据是两条连接都已从物理网卡地址重建到微软云端，即隧道不再承载它们；UI 徽标这一次没能截图取证 —— 手机连接窗口在当前无人值守的执行会话里起不来（`getApp` 20 秒超时，`isRunning` 仍是 `false`），没有去抢用户的可见桌面。

## v1.2.4 — 2026-12-23

**文档结构治理：895 行的单 README 拆成 README + `docs/` 四份专题，章节去掉中文序号**

README 到 895 行时已经不像说明书了：DNS 分域推导、三轮实验日志、排错手册全挤在首屏。这一版只搬结构、不改结论，分五个 commit 落地。

- **拆出四份 docs**（`3927eec`）：`docs/dns.md`（原 DNS 分域一节，子节 5.1–5.7 → 1.1–1.7）、`docs/troubleshooting.md`（观测与还原）、`docs/measurements.md`（三个实测小节 + 5.8 的实测证据）、`docs/internals.md`（与 gost 的取舍、实现要点、固有边界、泛化）。README 895 行 → 329 行。
- **原 5.8 三分**：「微信系直连」的开关用法升为 README 独立一节 —— 它在原第五节里自称「不是 DNS 问题」，却被塞进「DNS：曾经分了域」底下，属归类错误；实测证据进 `docs/measurements.md`，`docs/dns.md` 只留 1.1–1.7 的真 DNS 内容。
- **合并重复的上手节、去掉中文序号**（`41414fa`）：`## 三分钟上手` 与 `## 三、快速开始` 的三条命令逐字重复，删重复块，独有内容降为子节。一/二/三… 这些序号同时删掉 —— 章节增删要重编号，而 Markdown 目录与链接锚点都不依赖它们。README 329 行 → 308 行。
- **删本地备忘、约定并入目录、已知限制改名**（`b91d0dd`）：`## 仓库` 里那句「已初始化为 git 仓库…含一次初始提交（12 个文件）」已过期（当时实际 23 个，现为 28 个），连同「推到你自己的仓库」的命令块一并删掉；三条入库约定与 `data\` 清单说明并入 `## 目录`，它们回答的都是「这个目录为什么这样组织」。`## 已知限制` 改名 `## 日常注意事项`（它列的 7 条属操作层），并加一句指向 `docs/internals.md` 的机制层「固有边界」，两处零重叠。
- **顶部英文 tl;dr**（`b4fd6d6`）：只写不变量 —— what、route-only 方案为什么必然失败、中文正文与 `docs/` 才是权威。刻意不写命令、不写条数、不写耗时：README 里的 6115 / 4288 / 2.7s 会随清单与机器漂移，两处维护必然对不上，而漂移不报错比没有英文更糟。
- **合并分析脚本入库**（`c7d2e36`）：`state\aggregate-analysis.ps1` 在 `.gitignore` 覆盖的运行目录里，而 `docs/measurements.md` 4.3 拿它当「合并成更少条数不可行」的证据，读者 clone 下来根本没有这个文件。移入 `tools\` 并修三处：硬编码绝对路径改按 `$PSScriptRoot` 解析、补 UTF-8 BOM（PS 5.1 读无 BOM 的中文脚本会乱码）、单元校验里 `IPAddress::new([long])` 按网络字节序把 1.1.6.0 打成 0.6.1.1（连带注释里算错的十进制常量）。主分析路径不受影响，K 值表与 4.3 逐位一致。
- **目录树补全**：原树漏了 4 个已入库文件（`tools\update-wechat-extra.ps1`、`data\wechat-domains.txt`、`data\wechat-extra-v4.txt` / `-v6.txt`），而正文在引用它们。
- **两处运行产物标注**：`docs/dns.md` 的黑洞探测日志与 `tailnetsplit.ps1` 的同类注释，标明 `state/probe-nrpt-timeout.log` 属运行产物、未入库。
- **校验**：全库 Markdown 断链 0（按每个源文件所在目录解析相对路径，不从仓库根 `Test-Path`）；「第 N 节」式引用 0 命中；两个 `.ps1` 语法解析 0 错误；`tools/aggregate-analysis.ps1` 实跑通过单元校验。本文件里 `v1.2.3` 及更早提到的「README 第九节」等编号，指去掉中文序号之前的版本，现按标题检索。
## v1.2.3 — 2026-12-23

**`verify` 补上「IPv6 默认路由归谁」这一行 —— 以前这块盲区只写在 README 里让用户自查**

`v1.2.2` 那轮得出一个结论：这个工具该收尾了，唯一值得再动的就是这条已有盲区。它不新增能力，只是把「已经知道风险在哪、但工具不说」补成「工具直接给结论」。

- **新增 `Get-DefaultRoute6`**：取 `::/0` 的候选路由（接口别名与路由度量），再用 `GetBestRoute2` 问内核「一个公网 IPv6 目的地实际会走哪条」——谁赢以内核答案为准，不自己拿路由度量与接口度量重算优先级。取候选走 `TsRoute` 的整表快照而不是 `Get-NetRoute -DestinationPrefix '::/0'`：后者在本机实测要 **9.9 秒**，而整表快照只要 45 ms。`TsRoute` 不可用时退回 `Get-NetRoute` 加班路（慢，但一年也跑不了几次）。
- **这一行的代价**：本机实测该检查自身 **69 ms**（整次 `verify -NoProbe` 19.0～20.1 秒，与加之前同区间，落在波动内）。
- **`verify` 结论段新增一行 `IPv6`**：Tailscale 赢 → 灰字「海外 IPv6 经 exit node」；exit node 关着而物理网卡赢 → 灰字「exit node 未启用，IPv6 直出属预期」；**exit node 开着却由物理链路赢** → 黄字告警「海外 IPv6 未经 exit node，从物理链路直出」，附成因与处置（本工具不写这条路由；需要 IPv6 也经 exit node，去 Tailscale 管理台确认 exit node 的 IPv6 路由可用）。
- **只报告，不改判定与退出码**：`-Strict` 仍只作用于覆盖对账。这条判定与「出口探针只走 IPv4」的决定不冲突：它不联网、只读路由表。
- **`help` 与 README 同步**：`help` 的 `verify` 一行补「IPv6 默认路由归属」；README 第九节第 7 条由「让用户自查 `Get-NetRoute`」改为「`verify` 会判，附复核命令」，命令一览表与 `verify` 输出样例补上这一行。
- **实测**（本机 Win11，exit node 开启）：`::/0` 两条候选 Tailscale（if 33，路由度量 0）胜 以太网（if 15，路由度量 256），内核答案 `33|fd7a:115c:a1e0::53|::/0|0` 与之一致，输出「海外 IPv6 经 exit node」。
- **分支测试**：桩数据跑 10 组、覆盖两条取数路径（`TsRoute` 整表快照 / `Get-NetRoute` 兜底）：物理赢、Tailscale 赢、第三块网卡赢、内核答案与度量排序相反（确认文字不撒谎，胜出者排最前）、只有一条 `::/0`、没有 `::/0`、别名缺失；另用 AST 取出源文件里的输出块，在 4 种 `exit node 开/关 × 归属` 组合下各渲染一遍。`pwsh 7.6` 与 Windows PowerShell 5.1 的 `verify` 输出一致。

## v1.2.2 — 2026-12-22

**只重写 `verify` / `status` 的用户可见文案；逻辑、行为、退出码一律未改**

起因是逐句复核 `v1.2.1` 的输出：判定「国内探针未命中预期路径」那一条，归因、建议、指代三处都站不住。

- **归因改到可验证的机制**：原句把「探针域名被解析到境外地址」写成「请求本身走了 exit node」，会把人推去查 exit node，或去改分域清单。实际机制是端点由 CDN 承载，解析结果取决于当前 DNS——物理网卡采用境外解析器时，就近节点落在海外，与 exit node 是否接管无关。
- **建议不再自指**：原句「把域名加进 `data/cn-domains.txt`」，等于让用户为工具自己的探针域名去改他的分域清单，只让指标变绿、不改使用体验。改为指向端点选型标准：单 A 记录、解析落在国内（主端点即按此标准选取）。
- **去掉位置指代与跨分支指代**：原句「看第 3 节…」「别按那句改」，在单次输出里既没有编号章节、也没有指代对象。改为直呼「物理链路直连结果」「覆盖对账」，或直接陈述结论；`verify` / `status` 内「第 N 节」引用清零。
- **术语分层**：「这个地址不在国内路由内」改为「不在国内清单内，命中默认路由」——「国内路由」专指本工具写入表的那批条目，清单与路由表是两个概念，混用会误导排查方向。
- **判定改陈述句**：按「现象 / 成因 / 影响 / 处置」分行，去掉「多半」「假绿灯」「白费一次」「急就跑一次」这类推测、比喻与口语；`跑一次 apply` 统一为「执行一次 apply」（5 处，含 `status` 与 `help` 提示），`status` 暂停态「这是暂停前最后一次」改为「此为暂停前最后一次写入」。
- **`verify` 其余分支同步**：暂停态跳过覆盖对账的说明由「硬跑出来的是假绿灯」改为「路由不在表中时该判据恒为真，核对结果不具备判别力」；出口全不通时由「多半是端点自己不通」改为「故障更可能出在查询端点一侧，而非分流配置」。
- **实测**：`pwsh 7.6` 与 Windows PowerShell 5.1 解析均 0 错误；UTF-8 BOM 保留、全文件 LF（CR=0）；正常态 `verify` 的判定与 `v1.2.1` 逐字一致（仅措辞变化，行为未变）；残留扫描（「第 N 节」「别按」「那句」「跑一次」「多半」「假绿灯」）0 命中。

## v1.2.1 — 2026-12-22

**修 `verify` 的两处误导：出口探针在双栈机器上必然失败；暂停态下两个小节自相矛盾**

- **出口探针改成强制 IPv4**：新增 `Get-UrlBodyV4`，直接开 IPv4 socket 发 HTTP 请求（自行拆头、解 chunked），TLS 仍按原域名做 SNI 与证书校验，并保住 10013 错误码供 killswitch 判定。起因：双栈机器上 `HttpClient` 优先 AAAA，而回显端点多为双栈，返回 IPv6 文本被旧正则判成「返回里没有 IPv4」，于是「海外出口」长期误报失败。备选方案的实际排除理由：`HttpClient` 没有地址族开关；`SocketsHttpHandler.ConnectCallback` 赋 PowerShell 脚本块会抛 `There is no Runspace available to run scripts in this thread`；`curl.exe -4` 会吃掉 WSAEACCES，破坏 `blocked` 判定。
- **端点池按「先 A-only、双栈垫底」重排**：国内 `ip.3322.net` → `myip.ipip.net`；海外 `ipv4.icanhazip.com` → `api.ipify.org`（国内直连实测被重置，降为第二顺位）→ `ifconfig.me/ip`。
- **错误逐端点聚合**：以前只保留最后一个端点的错误，会把「主端点早就挂了」这条关键信息吃掉。3xx 重定向（报出 `Location`）与压缩体改成明确报「端点不可用」，不再当正文解析（也不跟随跳转）。
- **`verify` 认识 R3 暂停态**：暂停时第 5 段「覆盖对账」跳过并说明判据不成立（该节判的是「内核会不会选我们写的那条」，路由都不在表里时恒为真，是假绿灯）；第 6 段判定改为「已按 R3 暂停，0 条属预期」，并不再建议 `apply`；第 1 段海外行不再打「海外也走物理链路？」的黄字告警，改为说明「属预期」。
- **第 6 段补判定空档**：国内出口一个端点都没测通、而物理链路自检 `ok` 时，明确判「端点问题，不是分流写错」—— 以前这种情形一条判定都没有，只留「下一步 apply」，把人往错误方向推。
- **`state` 与实测冲突时以实测为准**：`pausedByExitNode` 仍为真但路由已全在位，报「分流已恢复」，不再报「还没写回」。
- **`status` 暂停态措辞**：国内路由行标「已按 exit node 关闭暂停摘除，属预期」，微信补充行改「已随暂停摘除」，`上次写入` 注明「这是暂停前最后一次」。
- **实测**（本机 Win11）：探针 国内 102～730 ms、海外（经 exit node）916～1331 ms，首次量到 exit node 出口 IP；`verify` 在暂停态与正常态、pwsh 7.6 与 Windows PowerShell 5.1 下输出一致；R3 摘除（3 s 内 4310/1830）与恢复（30 s 内自动写回）在真实 `watch` 上双向验证。

## v1.2.0 — 2026-12-22

**行为变更：exit node 关掉时自动摘除本工具的国内路由；`state` 改为单写者 + 原子写**

- **exit node 关闭 → 自动摘路由（R3）**：以前是「拒绝执行 / `-Quiet` 只警告」，结果是用户关了 exit node（或先关分流再关节点）后，4310 条 IPv4 + 1830 条 IPv6 硬件路由一直留在表里。现在 `apply` / `watch` 会主动摘掉它们，`state.json` 记 `pausedByExitNode` / `pausedAt`，`status` 显示「暂停原因」，exit node 重新启用后自动写回。安全边界两条缺一不可：前缀 ∈（当前清单 ∪ `state.json` 记过的 `extra4/extra6`），且 `(ifIndex, nextHop)` 与 `state.json` 记录一致 —— 不能用「当前探测到的上行」匹配，因为关节点的人往往同时在换网络，那样一条也删不到（v1.0.2 修的就是这类失效路由）。`-Force` 仍可强制铺路，且这条记忆只在当前拓扑内有效（exit node 回来 / `off` / `remove` 即清）。手动 `PAUSED` 优先级最高：它存在时 R3 完全空转，绝不改写。
- **单写者锁（R4a）**：`apply` / `remove` 期间独占打开 `state\.lock`（`FileShare.None`）。`watch` 抢不到只记一行 INFO 跳过本轮，交互命令等 2 秒后明确报错。不做「读锁里的 PID 判断陈旧锁」——独占句柄下别的进程连读都读不到，而进程退出时 Windows 内核自动释放句柄，这个问题在文件句柄模型里不存在。锁文件不删除（删-重建会产生竞态）。
- **原子写（R4b）**：`state.json`（apply / remove / exit node 暂停）、`PAUSED`、`dns-backup.json` 收口到同一个 helper：写同目录临时文件 → 一步替换（pwsh 7 用 3 参 `File.Move`，5.1 用 `File.Replace`；网络盘/跨卷降级为「删旧 + 改名」并 `WARN`）。并发跑 `status` / `verify` 不会再读到半截 JSON。
- **`-Force` 语义扩展**：从「明知 killswitch 在拦也硬写」扩展为「exit node 关着也硬写，且不被自动摘」。
- **实测**（本机 Win11）：关 exit node 后 `apply` 摘除 IPv4 4310 / IPv6 1830 条、`state` 记账正确、`status` 显示暂停原因；开回 exit node 后自动写回 4310/1830（写入 1.3 s、核对 0 失败）；`off` / `on` 全链路 1047 次并发读 `state.json` 0 次解析失败；锁占用时 `apply` 等待 2 秒后报错、释放后正常。

## v1.1.2 — 2026-12-22

**可信度：`verify` 新增「覆盖对账」，`status` 新增 watch 心跳**

两个新能力都只增不改：默认行为、退出码、路由写入逻辑一律不动。

- **`verify` 第 5 节「覆盖对账」**：前面几节看的是「路由表里有没有这条」，这一节问「内核给这个目的地**选的**是不是这条」。两者会不一致 —— 更具体的 TUN/VPN 规则、Hyper-V 默认交换机、用户自己加的 `/32` 都会把我们写的条目盖掉，而路由计数仍然是满的，这正是「数字全绿、流量没走对」的来源。反例会点名「实际命中了哪条前缀、哪块网卡、哪个网关」。默认抽样 200 条（族间按清单条数分配，族内按掩码长度排序后等距取，同一参数下结果可复现），`-Full` 全量；**默认只报告、不改退出码**，要接自动化就带 `-Strict`（有冲突返回 1）。微信补充段不参与抽样而是全量核对、单独计数。
- **`lib/TsRouteApi.cs` 新增 `BestRouteDetail`**：`BestRouteFor` 只回「接口|下一跳」，点名反例时不够用；新方法把命中路由的目的前缀一并带出。DLL 缓存按 `.cs` 时间戳自动重编，无需手工删。
- **`status` 新增「watch 心跳」行**：`12s 前（PID 16036，间隔 30s，第 118 轮）`。「任务已注册」只说明有东西会被拉起，卡死、被结束、空转都看不出来。`watch` 每轮把 `{at,pid,intervalSeconds,rounds,lastSigShort,version}` 覆盖写进 `state\heartbeat.json`（独立文件，不写 `state.json`，避免与 apply 抢锁），退出时再尽力写一次。超过 `3 × 间隔` 变黄，`10 × 间隔` 变红并给 `Start-ScheduledTask` 命令；文件缺失或损坏只提示、不报错。
- **分节编号**：`verify` 原「结论」由第 5 节顺延为第 6 节，`help` / `README` 同步。
- **`help` 补三项开关**：`-SampleN 200`、`-Full`、`-Strict`，并注明前三段之外新增的覆盖对账。

实测（同一台机器，以太网 / exit node `exit-node`）：

| 场景 | 结果 |
|---|---|
| `verify -NoProbe`（默认 200 抽样 + 补充段 25 条） | 核对 225 条，225 条命中物理网卡，耗时 **82 ms**，退出码 0 |
| `verify -NoProbe -Full` | 核对 6140 条，全部命中，耗时 **1685 ms**（判据要求 < 5 s） |
| 人为制造冲突：临时把 `43.130.30.0/25` 指向 Tailscale if 38 | 点名 `✗ 43.130.30.0/24 实际命中 43.130.30.0/25 → Tailscale (if 38) gw 100.100.100.100（补充段）`；测试路由已删除、`Get-NetRoute` 复核无残留 |
| 同上再带 `-Strict` | 输出 `-Strict：覆盖异常 1 条，退出码 1`，`$LASTEXITCODE` = 1 |
| `task-install` 后用新脚本重启 watch | `status` 显示 `19s 前（PID 52340，间隔 30s，第 2 轮）`，绿色 |
| 连续 4.5 分钟每 20 秒采样心跳年龄 | 最大 26 s（黄灯阈值 90 s），**全程无黄灯** —— 防的正是「每 10 轮写一次」那种阈值矛盾 |
| 删掉 / 写坏 / 把时间设到 20 分钟前 | 分别显示「无心跳」「读不出来，下一轮会覆盖」「⚠ 心跳停滞 + 重启命令」，均不抛错 |
| 心跳文件归属 | `git check-ignore` 命中 `state/`，不进版本库 |

## v1.1.1 — 2026-12-22

**体验修复：锁定的上行失效不再打死 watch；`task-install` 会换掉旧 watch 进程**

- `Get-Uplink`：`-UplinkAlias` 锁定的网卡不存在、或该族没有网关时，**回退自动探测**而不是 `throw`。旧实现里这个 `throw` 落在 watch 主循环的 `try` 内 → 每轮异常、指数退避到 300 秒，**连 IPv4 分流一起停摆**，路由还指着已经失效的网关。锁定本意只是防「SYSTEM 环境把没插线的那块当成上行」，不该变成硬约束。回退时在候选对象上挂 `FallbackFrom`，由调用方按「状态变化」提示一次：`watch` 只在切入/切回时各打一行，`apply` 每个进程最多一行，`status` 在 `IPv4` 行下面显示 `↳ -UplinkAlias 锁定的 '…' 当前不可用，已回退自动探测（本次用 '…'）`。
- 自动探测段抽成独立函数 `Get-UplinkAuto`，锁定路径与自动路径复用同一套判据，避免两处逻辑漂移。
- `task-install`：注册任务后**结束正在跑的旧 `watch` 进程并由任务重新拉起**，再回读新 PID 写日志。`Register-ScheduledTask -Force` 只改任务定义，不替换已运行的解释器进程 —— 那个进程会一直加载着旧脚本直到重启机器，用户以为「应用最新配置」其实没有。找不到旧进程时也会 `Start-ScheduledTask` 一次，确认不到新 PID 则给 WARN。
- 文档：`-IncludeWechat` 统一写成 `setup -IncludeWechat`（并注明 `apply -IncludeWechat` 等效）；「已知限制」补 `task-install` 锁网卡的取舍与自动回退；「换 Wi-Fi 要跑 apply」那条改成「换脚本后重跑 `task-install` 即可，不必重启机器」；「前提」表格补一句「提权窗口跑完会自己关，结果回显在当前终端」；`patches/` 段前置一句「只想先用起来的话，补丁不用管，`setup` 会自动解锁」；修正一处单条有序列表的排版残骸。

实测（同一台机器）：

| 场景 | 结果 |
|---|---|
| `status -UplinkAlias "不存在的网卡"` | 不再报错退出；显示实际探测到的上行，并在下面一行给出回退说明 |
| `apply -UplinkAlias "不存在的网卡"` | 正常写入（用自动探测到的网卡），日志 `上行回退：…` 只出现一次 |
| 重跑 `task-install` | 日志先 `结束旧 watch 进程 PID …`，随后 `watch 已用新脚本拉起（PID …）`；回读进程创建时间已更新 |
| 默认 `status` / `apply`（锁定网卡可用时） | 行为与 v1.1.0 完全一致，无额外日志 |
| `setup -IncludeWechat` / `setup -IncludeWechat:$false` | 4310/1830 与 4288/1827，两个方向都对（此前文档只写了 `apply -IncludeWechat`，实际 `setup` 一直可用） |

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
