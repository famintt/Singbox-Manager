# Singbox Manager

**在线一键命令生成器：<https://sbm.1733.dpdns.org>**（即本仓库 `interface/worker.js` 的部署，可自行用 Pages/Workers 托管）—— 填协议端口即可生成下面的环境变量一键安装命令。

面向常用 `sing-box` 场景的管理脚本：安装核心、添加节点、生成分享链接、自动保活一体化，支持 VLESS+Vision+Reality / Snell v5/v6 / VLESS-WS-TLS / AnyTLS / VLESS-Argo / TUIC v5 / Hysteria2 / SOCKS5；并附带独立的 **MTProxy（Go mtg）** 管理脚本。

## v2.3.0 审计升级

- cloudflared 未知新版默认回退可信固定版本；首次观察必须显式设置 CLOUDFLARED_ALLOW_TOFU=1。先保存观察摘要，再发布候选；摘要、权限、发布或候选运行检查失败都会保留旧二进制。缓存表示本机观察，不冒充官方验证或安装完成回执。
- 下载的所有来源、curl/wget 和重试共享一个总预算；核心及隧道候选的 version/config 检查增加执行时限。固定 cloudflared 为 2026.12.0，四架构摘要与官方 Release 相符。
- 根据进程实际 cgroup v1/v2 路径和可见祖先确定内存上限；memory.high 单独作为压力信息。核心、多个 Argo、临时订阅隧道及 Otter 统一分配预算，资源不足时拒绝组合。
- 核心迁移至专用 singbox-manager 账户，配置及私钥按组只读，缓存独立可写；订阅、重启和回滚流程补齐目录遍历权限。Otter 使用本项目专属单元、精确二进制/参数及 PID 出生身份，避免停止其他项目的同名进程。
- 更新保存代码与组件阶段回执；中断后识别待重试阶段。卸载全程持外部锁、停止失败即保留安装，删除前保存校验恢复包；保留共享 mtp/cloudflared 及系统依赖包。
- doctor 为只读诊断；非终端及 NO_COLOR 禁用颜色/清屏。网页增加动作预览、默认追加、覆盖独立确认、秘密遮蔽及显式完整命令复制。
- 新显式 sub_machine 在安装/生成订阅前校验：1–64 位 ASCII 字母、数字或连字符，首位字母或数字，大写转小写。旧已保存别名继续兼容旧 slug 规则；新输入不再把空格和任意标点静默合并为同一路由。

逐项验收、回归入口和范围见 [2.3.0 升级验收](docs/upgrade-2.3.0.md)。前端自动回归不等同于浏览器、360px 或键盘人工验收。sub_token 兼容回退仍保留，独立读写凭据需显式配置；未测量的吞吐或节省内存比例不作承诺。

## v2.2.3 cloudflared 策略标签与停止保护

正确固定摘要的策略标签统一为 pin/latest/sha256；resolver 检查退出码并保留空摘要字段。systemd 停止及卸载停止失败返回非零；网页默认动作改为 ins。

## v2.2.2 cloudflared 跟随最新版时的解析修复

- `cloudflared_resolve_target` 的输出改为以 `|` 分隔三段：`版本|摘要|模式`。
  此前用空格分隔，新版本没有缓存摘要时中间字段为空，Bash 的 `read` 会把连续空格折叠，导致 `模式` 被读进 `摘要`、`模式` 变空，首次安装直接校验失败。
- 读取端统一 `IFS='|' read -r version expected mode`，并校验 `mode` 非空。
- 冒烟测试改为按字段断言，覆盖「空摘要不丢字段」场景。

## v2.1.11 菜单合并：安装/更新一步到位

原来的「1. 安装/更新核心组件」只换内核、不换代码，「7. 更新项目文件」只换代码、不重渲染配置，单独执行任一项都会留下“代码新/配置旧”或“配置新/代码旧”。现在两项合并为「1. 安装/更新（代码+组件+配置）」：先检查最新发布版本，有新版就用新代码更新项目文件，再以新进程执行 `sbm core` 完成内核/cloudflared 安装、配置重渲染、单元重建与服务重启；版本已最新时直接重装组件。`7` 已取消，原 8/9/10 顺延为 7/8/9。CLI 新增 `sbm core`（仅重装组件与配置，不更新代码）。

## v2.1.8 cloudflared 固定版本更新到 2026.12.0

`cloudflared` 的固定版本从 `2026.8.3` 提升到 `2026.12.0`（四个架构 SHA256 全部重算）。同时新增 `scripts/update-cloudflared-pin.sh`，把"每月检查并更新固定版本"变成一条命令；`--check` 模式可用于每月巡检，落后时返回非零。

## v2.1.4 安装器兼容 BusyBox flock

BusyBox 的 `flock`（Alpine 等精简系统默认）不支持 `-w 30`，安装器在 `v2.1.3` 及以前会直接报 `无法获取安装事务锁。` 并退出。现在先尝试 `flock -w 30`，失败则退回 `flock -n` 每秒重试，最多等 30 秒；两个实现都会在超时后给出同样的错误。其余逻辑不变。

## v2.1.3 版本号一致性修复

v2.1.2 的标签与发布包内含 `VERSION=v2.1.2`，但仓库中的 `VERSION`、`sb.sh`、`mtp.sh` 仍停留在 2.1.1，导致 `tests/smoke.sh` 与 `scripts/check-version.sh` 失败，Release 也只上传了 bundle、缺 `install.sh`/`install.sh.sha256`/`checksums.txt`。本版只补齐版本号与发布资产，不改运行逻辑；代码内容与 v2.1.2 相同。

## v2.1.2 审计维护

本版固定使用 **sing-box 1.14.0**，重点修复整版本回滚、重装信号恢复、服务健康失败状态、DNS 解析与持久化、订阅诊断及前端开关隔离。节点显示名继续保留输入的大小写和原始机器名。

- 更新及 `rep` 在停止现有进程前准备完整、校验过的快照。更新先安装支持恢复的加载器及入口，再替换普通模块；新入口和 watchdog 在读取业务状态前恢复未提交事务。`INT`/`TERM` 自动恢复，`KILL` 后由下次入口恢复；尚未替换到恢复加载器的旧入口需重跑本版安装器。恢复失败会保留标记并拒绝继续，勿手动删除恢复目录。无 `flock` 时，不要让仍运行的 2.1.0 旧会话与新版票据锁混用。
- `start`/`reload` 会传播核心配置检查、管理器启动、进程存活和 TCP readiness 失败。SOCKS5 白名单启用时，缺工具、空或非法来源、IPv6 规则缺失、规则安装失败均拒绝启动。
- `dns_servers` 和 HY2 `bbr_profile` 采用非空环境变量 → 已保存设置 → 默认值的优先级，成功配置检查后持久化。DNS 支持显式端口、IPv6 与 HTTPS/H3 路径；1.14.0 会改变 query 与 `%2F` 的请求语义，当前明确拒绝这两类输入。
- 新快照必须含文件清单及 SHA256，并校验证书/私钥配对。旧版无清单快照及引用托管证书目录以外文件的节点会被拒绝恢复/快照，需先迁移并生成新快照。系统包、swap、cron 与服务 enable 状态不属于文件快照；恢复临时 Argo 隧道时公网域名可能重新分配。
- 共享 Sub-Store 写入默认拒绝，只有显式 `sub_shared_write=best-effort` 才允许，且仍存在跨机器并发丢更新风险。新机器采用独立持久身份；已有显式别名保留，经本地成功记录严格核验的旧缓存可恢复原别名。缓存冲突、后端或凭据不符、opaque URL 等证据不足时保留原 URL 并拒绝自动切换，需显式设置 `sub_machine`。

## v2.1.9 审计整改（2026-12-04）

- Otter 下载改为失败关闭：静态构建带固定摘要，不可用时不再回退未校验的官方 latest（官方构建需 `OTTER_ALLOW_UPSTREAM=1` + `OTTER_UPSTREAM_SHA256`）
- Otter 候选二进制先验证可执行再原子替换，避免半截文件覆盖可用版本
- Otter systemd 单元加 `NoNewPrivileges`/`PrivateTmp`/`ProtectSystem=strict`/`ReadWritePaths` 等收紧边界
- `start_service` 与 `stop_service` 对称同步 Otter 侧车
- 卸载先把依赖回执转存到临时文件再删 BASE_DIR，避免“无回执”导致误删被替换的二进制

## 快速安装

```bash
bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
sbm          # 打开交互菜单
```

无 curl 的精简系统（如纯净 Alpine）可用 wget，或让命令自动回退：

```bash
bash <(wget -qO- https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh 2>/dev/null || wget -qO- https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
```

## 环境变量一键安装

端口变量启用对应协议，其余可选；`rep` 清空重建（适合首次/重置），`ins` 保留已有节点追加：

```bash
vlrt=2083 hypt=2082 name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
vlrt=2083 hypt=2082 name='HK' sbm rep      # 已安装时
```

| 变量 | 说明 | 默认 |
|---|---|---|
| `vlrt` `snpt` `wspt` `tupt` `anypt` `hypt` `socks5pt` | 各协议端口，填了即启用（`snpt`=Snell，默认端口 24443） | 不启用 |
| `argo=vlpt` `argo_pt` | 启用 VLESS-Argo；本地端口（`argo` 也可直接填 2-65535 的数字作为本地端口，等价于 `argo=vlpt argo_pt=数字`；`1`/`true` 仍为纯开关语义） | 8001 |
| `agn` `agk` | Argo 固定隧道域名 + Token（临时隧道留空） | 临时隧道 |
| `cdn_host` | CDN 中转连接地址（优选 IP/域名），WS-TLS CDN 使用（Argo 也可回退使用） | `saas.sin.fan` |
| `argo_cdn_host` | **Argo 专属优选域名**，独立于 `cdn_host`（v0.3.3；留空回退 `cdn_host`） | `cdn_host` |
| `argo_cdn_port` | **Argo CDN 转发端口**（如 443/2053/2083/2087/2096/8443），独立于 `cdn_port` | `443` |
| `ws_mode` | WS-TLS 连接方式：`cdn`（经 `cdn_host` 中转）或 `direct` 直连服务器 IP（脚本后端保留，命令行可设）。注意：网页生成器填写 `wspt` 后**强制下发** `ws_mode=cdn` 与 `cert=custom`（未粘贴证书内容时后端回退自签，仍按 Full 模式使用） | `direct` |
| `cdn_port` | WS-TLS `cdn` 模式使用的 CDN 转发端口（如 443/8443/2053/2096） | `443` |
| `ws_cdn_cf_host` | ws_cdn 共享 CDN 连接地址（专用前缀，覆盖 `cdn_host`） | `cdn_host` |
| `ws_cdn_cf_pt` | ws_cdn 共享 CDN 转发端口（专用前缀，覆盖 `cdn_port`） | `cdn_port` |
| `ws_cdn_sni` | **必填**：ws_cdn 回源域名 = 客户端 SNI/Host（默认同连接地址，可单独设真实回源域名） | 连接地址 |
| `cert` | 源站证书方式：`self`（自签 99 年，配 Cloudflare SSL=Full）/ `custom`（Cloudflare Origin CA 或有效证书，配 SSL=Full(Strict)） | `self` |
| `cert_b64` `key_b64` | `cert=custom` 时直接粘贴的源站 PEM 证书/私钥内容（base64，界面自动编码；服务器解码后写入托管证书目录，无需先上传文件） | 无 |
| `cert_path` `key_path` | `cert=custom` 时源站证书/私钥文件路径（兼容旧方式：先上传到服务器；`cert_b64`/`key_b64` 优先） | 自签路径 |
| `ws_cdn_vless_cf_host/ws_cdn_vless_cf_pt/ws_cdn_vless_sni` | VLESS 专属覆盖（优先于 `ws_cdn_*` 共享值） | 共享值 |
| `confirm_default_cdn=1` | 确知并接受默认优选域名时消除对应警告 | 未设置 |
| `uuid` | VLESS/TUIC 共用 UUID | 自动生成 |
| `passwd` | AnyTLS/HY2/TUIC/Snell 密码（Snell 即 PSK，v6 至少 12 字符） | 自动生成 |
| `name` | 节点名前缀（生成 `HK-Reality` 等） | 内置默认名 |
| `vl_sni` `ws_host` `tu_sni` `any_sni` `hy_sni` | 各协议 SNI（ws_host 仅供命令行 `ws_mode=direct` 直连用；界面 WS 已仅 CDN，SNI/Host 用 `ws_cdn_sni`） | 见说明 |
| `ws_path` | WS 路径 | 随机 |
| `up_mbps` `down_mbps` | HY2 带宽 | 200 |
| `socks5_username` `socks5_password` | SOCKS5 账号 | user / 随机 |
| `net_tune` | 网络内核调优（BBR + fq + 按内存档位的 TCP 缓冲；`0/off/no` 关闭） | 开启 |
| `net_tune_mtu` | 可选：显式设置默认网卡 MTU（576-9000）；不填表示保持系统现值（推荐，避免破坏 PPPoE/隧道） | 不修改 |
| `net_tune_fq_quantum` / `net_tune_fq_initial_quantum` | fq qdisc 参数（默认 18028 / 90140） | jyucoeng 默认值 |
| `net_tune_buffer_mb` | 可选：强制 TCP 缓冲 MB；不填时按内存自动（<256MB=16，>=256MB=32） | 自动 |
| `net_tune_tcp_limit_output_bytes` | 单次发送配额（默认 4MB） | 4194304 |
| `auto_fw` | 一键安装后自动放行节点端口（ufw/firewalld/iptables；`/etc/iptables` 存在时顺带持久化 rules.v4）；`0/off/no` 关闭 | 开启 |
| `sub` | `sub=1` 启用订阅生成；配合 `sub_mode=worker` 或 `sub_mode=substore` | 关闭 |
| `sub_mode` | 订阅模式：`worker`（固定 Worker）、`substore`（Sub-Store 直报）或 `temp`（临时隧道，兼容旧用法） | `temp` |
| `sub_domain` | sub-worker 域名，或 Sub-Store 后端根地址（如 `https://substore.example.com`） | 空 |
| `sub_token` | sub-worker 的 `TOKEN`；Sub-Store 模式下为可选 Bearer Token | 空 |
| `sub_api` | Sub-Store API 类型：`official`（`/api/sub/:name`）或 `cloudflare`（Cloudflare-native `/api/sources/:name`） | `official` |
| `sub_target` | Sub-Store 上报目标：`SingBox`、`ClashMeta`、`JSON`，或 `auto`（下载链接不带 target，由后端按客户端 UA 自动选择）；官方生产器名区分大小写，`SingBox` 归一成 `sing-box`、`ClashMeta` → `mihomo` | `SingBox` |
| `sub_machine` | 显式别名限 1–64 位 ASCII 字母、数字或连字符，首位字母数字，大写转小写；全新机器留空使用稳定 ID，旧保存别名兼容迁移；与显示名分离 | 稳定 ID |
| `sub_machine_id` | 本地持久身份，首次自动生成并保存；不要复制到另一台机器 | 自动生成 |
| `sub_shared_write` | 共享 Sub-Store 写许可；仅 `best-effort` 明确放行，仍无跨机原子性 | 拒绝共享写 |
| `sub_allow_http_loopback` | 仅 `1` 允许 HTTP 到字面 `127.0.0.1` / `localhost` / `[::1]` | 关闭 |
| `sub_debug_raw` / `sub_debug_retention_hours` | `1` 才保存私有原始诊断；保存期 1–168 小时，后续上报/诊断清理过期文件 | 关闭 / 24 |
| `sub_shared` | Sub-Store 共享订阅模式；`1` 时以共享名为目标，还须显式配置写许可 | 关闭 |
| `sub_shared_name` | 共享订阅名；留空回退 `sub_machine` | 空 |
| `sub_collection` | Sub-Store 组合订阅/分组名（可选，仅状态展示与外部编排使用） | 空 |
| `server_ip` | 分享链接使用的服务器 IP；默认自动探测 | 自动 |
| `direct_host` | 直连协议链接显示的域名，优先于 server_ip/public_ip | 空 |
| `reality_private` / `reality_public` | 固定 Reality 密钥对（必须成对提供） | 自动生成 |
| `socks5_wl_flag` / `socks5_ips` | Socks5 源地址白名单（iptables；逗号分隔 IP/CIDR） | 关闭 / 空 |
| `debug_flag` | 调试日志开关（1=debug） | 0 |
| `sub_port` | 临时订阅 HTTP 服务监听端口（仅 `127.0.0.1`，不占公网端口） | `18080` |

## Snell（v5/v6）

`snpt=端口` 会创建一个 **Snell v6** 入站（sing-box 1.14+ 原生实现；默认版本 **6**，默认端口 **24443**）。Snell 是 Surge 系协议，支持 TCP + UDP over TCP；不需要 Reality 密钥、证书或 SNI。

```bash
snpt=24443 sn_version=6 name='HK' bash <(curl -fsSL .../install.sh) rep
# 或
sbm add --protocol snell --port 24443
```

- 默认 `sn_version=6`，PSK 至少 12 字符；Clash/Mihomo 客户端必须使用 **Mihomo 1.19.34 或以上内核**。如需兼容旧客户端，可显式设置 `sn_version=5`。已有显式指定版本的节点不会自动迁移。
- `passwd` 即 PSK；留空自动生成 16 字节随机值。
- Snell 没有官方通用 URI；`sbm list` 输出的是 Loon/Surge 通用行：
  `名称 = snell, 服务器, 端口, psk=..., version=6, reuse=true, tfo=true`
  Sub-Store 可直接解析该行并转换为 Surge/Mihomo/sing-box。
- CLI：`--protocol snell`、`snell-v5`、`snell-v6`；旧 `vless-xudp` 节点仍可读取/显示，但新建节点不再提供。
- 服务端配置（由 sbm 生成）核心字段：`type=snell`、`version`、`psk`、`listen_port`；不包含 TLS/Reality。

> v2rayN 暂不支持将 Snell 订阅导入为独立节点；选择 sing-box 核心不会改变这一订阅解析限制。Clash/Mihomo 订阅 Snell v6 需要 Mihomo **1.19.34+**，仅更新客户端界面不等于升级内核。

## WS-TLS + CDN（CF 证书方案）

WS-TLS 的 CDN 中转采用 **Cloudflare 证书方案**：源站只有一个 TLS WS inbound（端口 `wspt`），即**统一的回源端口**，不再生成明文 HTTP 回源 inbound、不再依赖 nginx。Cloudflare 边缘 SSL 模式设为 **Full** 或 **Full(Strict)**，以 HTTPS 回源到该 TLS 端口。

- **Full（推荐，默认 `cert=self`）**：源站用内置自签证书（99 年）即可，Cloudflare 边缘→源站全程加密但**不校验**源站证书，无需任何额外文件。
- Web 生成器“源站证书”默认选中 **自签证书**；只有 Full(Strict) 才需要切到“粘贴证书”并填 Origin CA 证书/私钥。
- **Full(Strict)**：Cloudflare 会校验源站证书，需选 `cert=custom`。在 DNS 控制台 SSL/TLS → Origin Server → Create Certificate 生成 **Cloudflare Origin CA 证书**，把证书与私钥全文**直接粘贴**到生成器（自动以 base64 传服务器解码存储），无需先上传文件。

端口关系：客户端连 `cdn_host:cdn_port`（443/2053/2083/2087/2096/8443），SNI/Host 用**必填**的 `ws_cdn_sni`；Cloudflare 收到回源域名后按 SSL 模式把请求以 HTTPS 转发到源站。回源默认目标是 **443**，故建议直接设 `wspt=443`（此时 `wspt` 即统一端口）；若 `wspt` 用其他值，需在 Cloudflare 控制台为该域名添加 **Origin Rule**，把 443 改写为你的 `wspt`。

```bash
# 示例：CDN 中转，Full 模式（自签证书，零额外准备）
wspt=443 cdn_host=你的优选域名 cdn_port=443 ws_cdn_sni=ws.example.com name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)

# 示例：CDN 中转，Full(Strict)（Cloudflare Origin CA 证书，PEM 内容 base64 后直接传，界面自动处理）
# cert_b64 与 key_b64 用界面生成器粘贴证书/私钥内容即可，无需手写 base64
wspt=443 cdn_host=你的优选域名 ws_cdn_sni=ws.example.com cert=custom cert_b64=... key_b64=... name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
```

> 兼容性：v1.2.3 遗留的 `ws_cdn_origin_port`（明文 HTTP 回源 inbound）已废弃，升级后源站自动只保留 TLS inbound；已部署的 Cloudflare SSL 模式请从 **Flexible** 改为 Full/Full(Strict)，否则回源到 80 将无法工作。

## 命令行

```text
sbm           交互菜单（安装/添加/查看/删除/重启/状态/更新/卸载/全局设置）
sbm rep|ins   环境变量一键安装（自动快照备份；rep 端口非法时直接拒绝，不动现有数据）
sbm list      查看节点与分享链接
sbm sub [文件] 输出 base64 订阅（不带参数打印到 stdout，带文件参数写入文件）
sbm sub url   启动订阅 HTTP 服务+临时隧道并输出订阅链接
sbm sub start|stop|status 管理订阅服务
sbm delall    删除全部节点（含证书，自动快照）
sbm restore   从最近一次快照恢复节点
sbm un        卸载
```

分享链接默认使用 IPv4；菜单「9. 全局设置」可切换 `v4 / v6 / auto`（仅双栈机器需要调整）。

## Otter 节点（自研协议侧车）

otter（https://github.com/virgo699/otter-proxy）是自研协议：sing-box / mihomo / xray 都不能作为客户端连接它。因此管理器把它做成**独立侧车进程**托管，而不是写进入站配置：

- 每个 otter 节点一个目录：`${BASE_DIR}/otter/<tag>/`，含 `server.toml`（DER 证书 + 私钥 + token）、`invitation.json`、`link.txt`；
- 证书必须是终端实体证书（`CA:FALSE` + `serverAuth`），上游用 rustls 校验，用普通自签会报 `CaUsedAsEndEntity`；
- 服务端二进制首次使用时从上游 Release 下载并校验 `SHA256SUMS`，装在 `${BASE_DIR}/otter/bin/otter-server`；
- 链接形如 `otter://<base64url(JSON)>#<server_name>`，**只能由 otter-client 导入**，不会出现在 Clash / sing-box / v2rayN 订阅里；
- 生命周期跟随管理器：`start`/`stop`/`restart` 会同步侧车，删除节点或卸载管理器会停掉并清理侧车与 unit。

```bash
# 端口下一行紧跟 Hysteria2，指定 SNI 与 QUIC
otpt=24444 ot_sni=www.apple.com ot_quic=1 name='HK' bash xm.sh rep
```

- `otpt`：otter 端口（必填）；
- `ot_sni`：证书 CN/SAN 与链接里的 `server_name`，默认 `www.apple.com`；
- `ot_quic`：`1` 同时监听 QUIC（UDP，与 TCP 同端口），`0` 只开 TCP；
- `ot_advertise`：链接里对外公布的地址，默认取 `direct_host` / `server_ip` / 公网 IP 加端口。

管理器只负责生成链接；客户端需要自行下载 otter-client 并用该链接导入：

```bash
otter-client run --link 'otter://...#www.apple.com' --socks-listen 127.0.0.1:1080
```

## 订阅设置（v2.0.0）

支持三种模式：固定 Worker、Sub-Store 直报、临时隧道。推荐固定 Worker 或 Sub-Store；两者都使用固定后端，服务器重启后订阅 URL 不变。

### Sub-Store 直报

管理器把 `sub/links.txt` 明文节点链接直接写入 Sub-Store 的 local 订阅，并输出 Sub-Store 下载地址：

```bash
sub=1 \
sub_mode=substore \
sub_domain='https://substore.example.com' \
sub_token='<Sub-Store API Token，可选>' \
sub_machine='my-node' \
sub_api='official' \
sub_target='SingBox' \
bash <(curl -fsSL .../install.sh) rep
```

- `sub_domain` 填 HTTPS 后端根地址，不要带 `/api` 或 `/download`；HTTP 默认拒绝，仅本地开发可显式设置 `sub_allow_http_loopback=1` 使用字面 loopback；
- `sub_api=official` 使用官方 `/api/sub/:name`（官方生产器名区分大小写，`SingBox` 归一成 `sing-box`，`ClashMeta` → `mihomo`）；`sub_api=cloudflare` 使用 Cloudflare-native `/api/sources/:name`，下载链接由 `/api/link/source/:name` 生成；
- `sub_target=auto` 时下载链接省略 `?target=`，官方后端按客户端 UA 返回 v2ray/Clash/sing-box 对应格式；
- `sub_token` 可选；填写后作为 `Authorization: Bearer` 发送；
- `sub_shared=1` 时目标由 `sub_shared_name` 指定；默认拒绝共享写，只有明确设置 `sub_shared_write=best-effort` 才执行。仓库没有后端 CAS/ETag 合同，本地锁及回读不能保证跨机原子性，要求一致性时请采用每机独立订阅并由后端组合；
- 写前读取远端，只精确替换本目标上一成功本机行，保留同名/同 CDN/同端点等归属不明确的行；写后回读校验，失败不提交本地成功状态，写入超时不自动重放。旧版全局快照不用于删除，升级首次可能保守保留重复行；
- 默认诊断仅含行数、字节与 SHA256；原始响应、节点链接不会进入默认日志。`sub_debug_raw=1` 的诊断保存在私有 0700 目录/0600 文件，过期清理依赖后续上报或捕获，清理并非定时器；
- 订阅地址形如 `https://substore.example.com/download/<name>?target=SingBox`；
- 需要 Sub-Store 后端可被 VPS 访问；Sub-Store 侧的下载/组合订阅配置由你在 Sub-Store 管理端完成。

### 固定 Worker

管理器以 `sub/links.txt` 明文节点列表作为唯一变化判断源；该文件内容未变化时不会重复上报，`<token>.txt` 只是派生的 base64 上传缓存。

```bash
sub=1 \
sub_mode=worker \
sub_domain='https://sbsub.example.com' \
sub_token='<sub-worker 的 TOKEN>' \
bash <(curl -fsSL .../install.sh) rep
```

- `sub_domain` 填 Worker 的自定义域名或 `*.workers.dev` 地址；
- `sub_token` 只填原始值，不要带引号或 `TOKEN=`；
- `sub_machine` 可选，未配置时使用独立持久 `sub_machine_id`，不会把显示名转小写来充当身份；已显式配置的旧别名继续原 slug 路由，同别名冲突需手动迁移，系统不会自动重命名远端订阅；
- `sub_read_token` 可选：**只读**用的订阅读取密钥，与 `sub_token`（上报写入）分离；两个都配置时上报用写 token、客户端读取用读 token；只配 `sub_token` 时行为与旧版一致，并打印一次"建议拆分"提醒；
- 静态订阅目录已隔离：对外只服务 `sub/public/`（仅 `index.html` 与 `<token>.txt`），`sub/token`、`sub/links.txt`、`sub/url`、`.report-*` 全部留在 `0700` 私有目录，不再可能被同一个静态服务顺带暴露；
- 安装完成后会输出：

```text
https://sbsub.example.com/sub/<machine>/<TOKEN>
```

- 也支持全量合并地址：`https://sbsub.example.com/sub/<TOKEN>`（不带 `/all`）；
- 相关命令：`sbm sub url`、`sbm sub status`、`sbm sub stop`；
- Worker 不可达时不会影响 sing-box 节点安装，只打印订阅上报失败警告。

兼容旧的临时隧道模式：不设置 `sub_mode=worker` 时，`sub=1` 仍会在 `127.0.0.1:18080` 启动静态订阅服务并通过第二个临时 cloudflared 暴露；该域名重启会变化，仅适合测试。

## MTProxy（Go mtg，独立脚本）

与 `sb.sh` **完全分离**的 MTProxy 管理器（工作目录 `/opt/mtproxy`，systemd 服务 `mtp`，二进制 `mtg-go` 来自 jyucoeng/singbox-tools 官方 Go 构建镜像）。单用户模式，端口由你指定，伪装域名 / 通信密钥 / 监听模式（默认 v4）由服务器自动随机生成：

```bash
# 首次安装（配合网页生成器，端口即 mtpt；伪装域、密钥、模式全部随机）
mtpt=20086 bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)

# 已安装时直接管理
mtpt=20086 mtp            # 安装/更新（改端口自动重装）
mtp info                  # 查看已安装服务连接信息（tg://proxy 链接）
mtp restart               # 重启 MTProxy 服务
mtp un                    # 全量卸载并清理（服务/二进制/配置/日志）
```

| 变量 | 说明 | 默认 |
|---|---|---|
| `mtpt` | 监听端口（必填） | 无 |
| `mtp_domain` | 伪装域名 | 内置列表随机（apple/microsoft/amazon/bing/mozilla） |
| `mtp_secret` | 通信密钥（32 位 hex） | 随机生成 |
| `mtp_ip_mode` | 监听模式 `v4` / `v6` / `dual` | `v4` |

MTProxy 与 sing-box 互不依赖：卸载其中一方不影响另一方；`sbm un` 只卸载 sing-box 相关，MTProxy 需单独 `mtp un`。

## 项目结构

```text
sb.sh / mtp.sh / install.sh / lib/*.sh / metadata/upstream.env
scripts/watchdog.sh          保活（systemd timer 或 cron，每分钟）
scripts/build-release-bundle.sh
interface/                   网页命令生成器（Pages / Workers 部署）
tests/smoke.sh               冒烟测试
```

## 说明

- 同机共存与端口冲突（实测 38 台机队两轮验证）：clash api 默认端口 `19990` 被其他服务（如 mm/Mihomo Manager 的 mihomo 内核同样默认 19990）占用时，渲染配置会**自动换口并持久化**到 `settings.json`（显式 `clash_api_port=` 指定时只提示不擅改），sing-box 不再因 external controller 绑定失败无限重启、拖垮全部节点；`sbm doctor` 在服务未运行时输出可操作的原因（占用进程名/最近服务错误日志）
- 防火墙自动放行（实测 Oracle 官方镜像 iptables 默认 REJECT 入站、节点装好却外网不可达）：一键安装后自动对全部节点端口执行 `ufw allow`/`firewalld`/裸 iptables ACCEPT（幂等，best-effort，失败不影响安装）；`/etc/iptables` 存在时顺带 `iptables-save` 持久化；`auto_fw=0` 关闭；`sbm fw open/close` 与自动放行共用同一实现
- Reality SNI 探测按需执行：仅当确有 `vless-reality` 节点时才探测（并打印进度提示），无 Reality 的部署不再出现数分钟零输出等待（弱网/NAT 机上的 SSH 空闲超时高发点）
- `argo=数字端口`（2-65535）直接作为 Argo 本地端口启用节点，此前数字值被静默忽略导致纯 Argo 部署中止安装
- 稳健性：`rep`/`ins`/`delall` 前自动快照到 `backups/`（保留 10 份，目录含唯一后缀，且一并备份自签证书/私钥），`sbm restore` 一键回滚；`rep` 在"清空已有节点后"至"提交前"任一环节失败都会自动恢复到安装前状态；watchdog 每轮自动对账清理孤儿记录；Argo 临时域名经公共 DNS（DoH，A/AAAA 任一可解析即通过）发布确认后才写入节点；Argo Token 经环境变量传递，不出现在进程命令行
- 进程识别：service/watchdog 的存活判断与清理全部做 PID→预期二进制的身份校验（`/proc` 可用时），PID 被复用不会导致漏重启或误杀；临时 Argo 隧道日志每次启动截断，避免旧进程残留域名被误解析
- 交付韧性：sing-box 与 cloudflared 使用固定版本及 SHA256，先校验下载候选再安装；校验失败保留旧二进制，禁止以运行时版本自报代替完整性校验。现有可用 cloudflared 不会仅因固定后备版本较旧而被降级。
- 低内存：sing-box/cloudflared 按物理内存与 cgroup 上限自动设置 `GOMEMLIMIT` 软上限（防 OOM）；cloudflared 默认 `http2` 模式压内存尖峰；低于 200MB 内存自动提示资源约束
- 保活：systemd 环境用 service + timer；OpenRC/无 systemd 用 cron + pidfile，cloudflared 异常退出约 1 分钟内自动拉起
- WS-TLS CDN 证书方案：CDN 中转统一单端口（`wspt`=回源端口），Cloudflare SSL 用 Full/Full(Strict) 以 HTTPS 回源；`cert=self` 自签即可支持 Full，`cert=custom` 供 Full(Strict) 用 Cloudflare Origin CA 证书；已废弃 `ws_cdn_origin_port` 明文回源。
- WS-TLS CDN 证书粘贴式导入：`cert=custom` 时界面直接把 PEM 证书/私钥内容粘贴进命令（`cert_b64`/`key_b64`），服务器解码写入托管目录自动加载，无需先上传文件；`cert_path`/`key_path` 文件路径方式保留兼容。
- 网络内核调优（统一标准，默认启用）：`BBR + fq`，**不测速、不推断带宽**；TCP 缓冲按物理内存选择：`<256MB` 用 16MB，`>=256MB` 用 32MB；`tcp_mem` 按 `max=min(RAM/4,128MB)`（下限 16MB）、`low=max/4`、`pressure=max/2` 推导；收发默认 256KB，并补齐 `somaxconn/netdev_max_backlog/tcp_fastopen/tcp_mtu_probing/tcp_tw_reuse/ip_local_port_range/tcp_slow_start_after_idle=0`；不设 `tcp_notsent_lowat`。参数持久化到 `/etc/sysctl.d/99-singbox-manager-net-tune.conf`，watchdog 每分钟检查并补齐重启后丢失的 fq qdisc（容器 noqueue 网卡自动跳过）；菜单 **8. BBR+FQ+统一网络调优** 可随时重应用/查看。
- 按需交付：`cloudflared` 仅在启用 Argo（环境变量 `argo` 或已存在 `vless-argo` 节点）时安装；纯 Reality/WS/TUIC/HY2/SOCKS5 部署不再白占约 40MB 磁盘；无 Argo 时更新/重装会自动回收未使用的 cloudflared，添加 Argo 节点时再按需安装。
- 输出格式：`sbm list` / 安装结果改为**名称一行、分享链接单独顶格一行**（前后留空行），终端里双击/三击即可整行复制，不再把"链接: "前缀和 URL 混排。
- 安全：`set -eEuo pipefail`、`umask 077`、secrets/证书/pid 全部 600；分享链接 authority 对 IPv6 正确加方括号（不再先做查询参数编码）；`build_share_link` 局部变量隔离（`fp` 不泄漏到全局）
- CI：shellcheck / bash -n / shfmt / 冒烟测试 / 可复现 bundle 构建 / 版本与 `worker.js` 一致性门禁
- 上游版本见 `metadata/upstream.env`

## v2.0.0 说明

首个大版本，不含破坏性变更：命令行、环境变量、`nodes.json` 结构、分享链接格式与 v1.9.x 完全兼容，`sbm rep` / `sbm up` 可直接覆盖安装。

- 内容等同于 v1.10.0 的审计整改（见下节）加上完整机队回归：32 台（21 台常规 + 11 台 NAT）全部升级到本版，51 条节点，`doctor` 0 错误；Argo 29/29、AnyTLS 2/2、TUIC/HY2 18/20 通过，2 条失败经服务器回环自测确认是云侧 NAT 未映射 UDP 端口，与管理器无关。
- 版本号从 1.10.0 跨到 2.0.0 表示接口与行为已稳定，便于订阅端和脚本按大版本做兼容判断。

## v1.10.0 整改清单（安全 / 可靠性）

本版按第三方审计（P0→P2）逐项落地，回归门禁见 `tests/smoke.sh`：

- **SEC-01 订阅目录隔离**：公网静态服务只挂 `sub/public`；`token`/`links.txt`/`url`/上报临时文件留在 `0700` 私有目录；HTTP 进程按 PID→`/proc/<pid>/cmdline`（darkhttpd / http.server + 端口）校验后才会被杀；订阅内容生成失败时不再上报旧缓存。
- **SEC-02 MTProxy 加固**：`mtpt_secret` 强校验 `^[0-9a-fA-F]{32}$`，伪装域名按 RFC1123 校验；去掉 `sh -c` 拼接，改为数组直启并记录真实 PID；Telegram secret 拼接只对密钥用 `%b`，域名走 `%s`（不再解释转义）。
- **SEC-03 服务权限收窄**：systemd 单元去掉 `CAP_NET_RAW`，`ReadWritePaths` 收窄到 `logs/` 与 `runtime/`，`config.json` 与证书目录改为 `ReadOnlyPaths`。
- **SEC-04 端口暴露**：自动放行提前到 `render_config`/重启**之前**（先放行后监听）；SOCKS5 开启白名单时不再同时插入无条件 ACCEPT；跳转规则插到 `INPUT 1` 并清理同端口历史 `sbm_fw` 规则；CIDR 校验分 IPv4/IPv6；watchdog 每轮补回白名单链，把服务重启造成的暴露窗口压到 ≤1 分钟（非零暴露，见下）。
- **SEC-05 订阅 token 分权**：新增 `sub_report_token`（写）/`sub_read_token`（读），兼容单 `sub_token` 并告警；网页端新增读取密钥输入框。
- **A06 对账保护**：`reconcile_state` 用三态判定，JSON 损坏/读失败只告警跳过，不再把有效记录当"不存在"删除。
- **A07 事务与锁**：锁与回滚目录记录 `BASHPID`，非持有者不得释放锁或回滚；回滚改为按快照目录精确恢复；`rep` 失败回滚后重新拉起 Argo 隧道。
- **A08 整版本安装回滚**：仓库文件逐个原子安装，任一文件失败整批回滚到升级前；sing-box 内核下载后先校验再原子替换。
- **BUG 系列**：`ufw` 用 `Status: active` 判定（不再看退出码）；裸 iptables 同步 `ip6tables` 并只在该后端持久化；watchdog 加载 `upstream.env`、去掉 `eval`、假死时先杀旧进程再拉起；`--port/--proto` 缺值报 2 且端口限 1-65535；公网 IP 探测排除内网/TEST-NET 并压缩 IPv6；DoH 地址解析 path 与端口；证书通配符只匹配一级标签且大小写无关；`clash api` 只读路径不再写 `settings.json`；`tune` 补 `net.core.{r,w}mem_max` 并按实际值打印；卸载不再 `pkill -x darkhttpd`（只清本实例）。
- **SUPPLY-01**：`install.sh.sha256` 由构建脚本生成，`scripts/check-version.sh` 校验其与 `install.sh` 一致。
- **仍未覆盖**：`lib/render.sh`、`lib/node-auto.sh` 尚未拆到 ≤600 行；sub-worker 侧的三类角色权限拆分属另一个仓库（`famintt/sub-worker`）；白名单恢复依赖 watchdog 周期，不是零暴露；重启瞬间仍可能丢失 INPUT 跳转。

## cloudflared 版本策略

cloudflared 是 Argo 节点的隧道客户端。默认 latest 通道查询官方 tag，并按以下顺序选择：

- 与固定版相同：校验 metadata/upstream.env 中的固定摘要。
- 本机已有观察摘要：校验本机 cloudflared-pin.env 缓存中的该版本摘要。
- 未知新版：默认回退可信固定版；仅显式 CLOUDFLARED_ALLOW_TOFU=1 时下载并计算首次观察摘要，候选检查与观察持久化成功后再发布二进制。
- 最新 tag 查询失败：回退可信固定版。未知 channel 直接返回错误。
- CLOUDFLARED_CHANNEL=pin：固定版本，不联网查询最新 tag。自选版本必须有匹配的可信摘要覆盖值。

首次观察只约束以后的同名字节，不证明首次下载身份。历史缓存仍按本机观察处理，不自动升级为官方认证摘要。官方 Release 页面可提供资产 SHA256，维护固定摘要时须核对资产名称、架构和版本；运行时解析不到可信摘要时不得据此默认执行未知候选。

### 月度检查要求

**每月至少检查一次**（建议每月 1 日，或每次发版前）：

```bash
bash scripts/update-cloudflared-pin.sh --check   # 落后返回 1
bash scripts/update-cloudflared-pin.sh           # 解析官方最新 tag 并更新版本与四个摘要
bash tests/smoke.sh                              # 必须通过
```

脚本通过 `git ls-remote` 解析版本（不调用 GitHub REST/GraphQL），资产走 `releases/download` 直链，下载后本地计算 SHA256 写回 `metadata/upstream.env`。内置固定版本是 `latest` 模式解析失败时的兜底，也是 `pin` 模式的目标版本，所以它仍要保持每月更新。

## 发布流程

1. 更新代码与 `VERSION`
2. 在 **Linux 原生文件系统**（或 CI runner）执行 `bash scripts/build-release-bundle.sh`，将新校验值同步到 `install.sh`；不要在 WSL `/mnt/*`（DrvFs 会伪造 0777 权限）或 Git-for-Windows/MSYS 下构建，否则 bundle 哈希与 CI 不一致
3. 上传 bundle、checksums.txt、install.sh、install.sh.sha256 到 GitHub Release

### 可选：二进制镜像源

在仓库创建 `upgrade-mirror` Release 并上传 `metadata/upstream.env` 中列出的 sing-box 压缩包与 cloudflared 二进制（文件名保持一致），弱网机器在官方源不可达时自动回退到该镜像；所有镜像文件仍执行相同 SHA256 校验。不上传镜像不影响正常功能。

## 注意事项

- `sbm rep` 会清空全部节点；`TUIC` 自签模式链接默认带跳过校验参数
- Argo 临时隧道域名会变化，用 `sbm list` 获取最新地址
