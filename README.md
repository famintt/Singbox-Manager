# Singbox Manager

## 项目介绍

面向 Linux 服务器的 sing-box 节点管理工具，提供核心安装、节点配置与分享、订阅上报、服务管理和备份恢复，并支持 Otter 独立侧车与 MTProxy。

[在线命令生成器](https://sbm.1733.dpdns.org/) · [下载与更新说明](https://github.com/famintt/Singbox-Manager/releases)

## 用法介绍

### 安装与一键部署

使用 root 用户或切换到 root shell 后执行。系统需要 Bash；Alpine 等精简系统请先安装 Bash。

```bash
bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
sbm
```

也可将 `curl -fsSL` 替换为 `wget -qO-`。运行 `sbm` 打开交互菜单，或通过在线命令生成器选择协议、端口和订阅设置。

安装并创建 Reality、Hysteria2 节点：

```bash
vlrt=2083 hypt=11443 name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh) ins
```

已安装时使用 `sbm ins` 追加节点；`sbm rep` 会按本次参数替换现有节点。

```bash
tupt=10443 name='HK' sbm ins
```

### 协议与常用参数

填写端口变量即创建对应节点，留空则不创建。端口范围为 1–65535，应避开已有服务；TUIC、Hysteria2 和 Otter QUIC 需要开放 UDP。NAT 主机还需映射所用 TCP/UDP 端口。

| 端口变量 | 协议 |
|---|---|
| `vlrt` | VLESS + Vision + Reality |
| `snpt` | Snell v5/v6，默认 v6，`sn_version=5` 选择 v5 |
| `wspt` | VLESS + WebSocket + TLS |
| `tupt` | TUIC v5 |
| `anypt` | AnyTLS |
| `hypt` | Hysteria2 |
| `otpt` | Otter 独立侧车 |
| `socks5pt` | SOCKS5 |
| `argo_pt` | Argo 本地监听端口，配合 `argo=vlpt` 使用 |
| `mtpt` | 独立 MTProxy |

Snell 客户端需支持相应版本；使用 Snell v6 时，Mihomo 内核需 1.19.34 或以上。

| 参数 | 用途 |
|---|---|
| `name` | 节点名称前缀，也用于 Otter 邀请名称 |
| `uuid`、`passwd` | 指定 UUID 或密码，留空自动生成 |
| `vl_sni`、`tu_sni`、`any_sni`、`hy_sni` | 对应协议使用的 SNI |
| `server_ip`、`direct_host` | 分享链接使用的公网地址或域名 |
| `reality_private`、`reality_public` | 固定 Reality 密钥对，需同时提供 |
| `socks5_username`、`socks5_password` | SOCKS5 用户名和密码 |
| `net_tune=0` | 关闭自动网络调优 |
| `tuic_zero_rtt=0` | 关闭默认启用的 TUIC 0-RTT |
| `up_mbps`、`down_mbps` | Hysteria2 显式带宽；留空使用自适应 BBR，已有节点的显式值继续保留 |
| `dns_servers` | 留空沿用已保存值或默认 DoH；`off` 关闭，可指定逗号分隔的 DoH 地址 |

### 日常管理

```bash
sbm                  # 交互菜单：安装、更新、节点、服务和设置
sbm list             # 查看节点与分享链接
sbm add --protocol reality --port 24483  # 添加 Reality 节点
sbm status           # 查看运行状态
sbm doctor           # 只读诊断
sbm logs             # 查看核心日志
sbm core             # 安装或更新核心组件并重建配置
sbm restore          # 从本地快照恢复
sbm delall           # 删除全部节点
sbm un               # 卸载管理器
```

管理器更新和服务重启可从交互菜单执行，建议每月至少检查一次更新。`rep`、`delall` 和 `un` 会改变现有部署，执行前请确认节点及备份。数据、配置与快照位于 `/usr/local/etc/singbox-manager/`。

### 订阅

使用 [sub-worker](https://github.com/famintt/sub-worker) 提供固定订阅入口。先配置 Worker 的读取与上报凭据，再创建节点：

```bash
vlrt=2083 name='HK' sub=1 sub_mode=worker sub_domain='https://sbsub.example.com' sub_machine='hk1' sub_read_token='<读取凭据>' sub_report_token='<上报凭据>' sbm ins
```

`sub_domain` 使用 HTTPS Worker 根地址，`sub_machine` 为稳定的机器别名。读取与上报应使用两个不同的凭据；单机地址为 `/sub/<machine>/<READ_TOKEN>`，合并地址为 `/sub/<READ_TOKEN>`。

```bash
sbm sub url          # 显示或生成订阅地址
sbm sub status       # 查看订阅状态与格式
sbm sub              # 输出 Base64 订阅
sbm sub stop         # 停止本地订阅服务
```

临时订阅使用 `sub=1 sub_mode=temp`，临时隧道域名可能变化。Sub-Store 直报示例：

```bash
vlrt=2083 name='HK' sub=1 sub_mode=substore sub_domain='https://substore.example.com' sub_api=cloudflare sub_machine='hk1' sub_token='<管理凭据>' sbm ins
```

`sub_api=official` 使用官方 API，`sub_api=cloudflare` 使用 Cloudflare-native API；`sub_target` 可选 `SingBox`、`ClashMeta` 或 `auto`。订阅格式需与客户端支持的协议匹配。

### CDN 与 Argo

WS 节点使用 `ws_mode=cdn` 启用 CDN 中转。`cdn_host:cdn_port` 是客户端连接的边缘地址，`ws_cdn_sni` 是真实回源域名，`wspt` 是源站 TLS 监听端口；使用非默认回源端口时需配置 Cloudflare Origin Rule。

`cert=self` 配合 Cloudflare Full；`cert=custom` 配合 Full (Strict)，并通过 `cert_path`、`key_path` 或 `cert_b64`、`key_b64` 提供有效源站证书。

```bash
argo=vlpt argo_pt=18080 name='HK' sbm ins
```

Argo 留空 `agn`、`agk` 时使用临时隧道；固定隧道需同时提供 `agn='<隧道域名>'` 和 `agk='<Token>'`。`argo_cdn_host`、`argo_cdn_port` 可指定客户端连接的边缘地址与端口，SNI/Host 仍使用隧道域名。部署后运行 `sbm list` 获取最终链接。

### Otter

```bash
otpt=24444 ot_sni=www.apple.com ot_quic=1 ot_quic_window=auto name='HK' sbm ins
sbm list
```

Otter 使用独立侧车进程，`ot_quic=1` 同时启用同端口 UDP/QUIC，`ot_quic=0` 仅使用 TCP。`ot_quic_window` 默认为 `auto`：检测到的内存至少 512 MiB 时使用 `high`，低于 512 MiB 时使用 `default`；可显式设为 `default` 或 `high`。

`ot_advertise` 可指定客户端连接的 `主机:端口`。`name` 前缀也写入邀请名称，例如 `name='HK'` 生成 `HK-Otter`。复制 `sbm list` 输出的 `otter://` 邀请到兼容客户端：

```bash
otter-client run --link 'otter://...' --socks-listen 127.0.0.1:1080
```

### MTProxy

MTProxy 使用独立的 `mtp` 命令：

```bash
mtpt=20086 bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
mtp info
mtp restart
mtp un
```

`mtpt` 指定监听端口；可选 `mtp_domain` 指定伪装域名、`mtp_secret` 指定 32 位十六进制密钥、`mtp_ip_mode=v4|v6|dual` 指定监听模式。`mtp info` 输出 Telegram 连接链接，MTProxy 与节点管理器分别卸载。
