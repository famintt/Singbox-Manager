# Singbox Manager

面向 Linux 服务器的 sing-box 节点管理工具，提供核心安装、协议配置、节点分享、订阅上报、服务管理、备份恢复及独立 MTProxy 管理。

[在线命令生成器](https://sbm.1733.dpdns.org/) · [下载与更新说明](https://github.com/famintt/Singbox-Manager/releases)

## 安装

使用 root 用户或切换到 root shell 后执行。系统需要 Bash；Alpine 等精简系统请先安装 Bash。

```bash
bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
sbm
```

使用 wget：

```bash
bash <(wget -qO- https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
```

安装器会准备依赖和管理命令。首次配置可使用交互菜单，也可以在在线生成器中选择协议、端口、节点名和订阅设置，再复制命令到服务器执行。

## 协议与端口

填写端口变量即启用对应协议，留空则不创建。端口范围为 1–65535；同一机器上的监听端口应避开已有服务。TUIC、Hysteria2 和 Otter QUIC 需要开放 UDP。

| 端口变量 | 协议 |
|---|---|
| `vlrt` | VLESS + Vision + Reality |
| `snpt` | Snell v5/v6 |
| `wspt` | VLESS + WebSocket + TLS |
| `anypt` | AnyTLS |
| `tupt` | TUIC v5 |
| `hypt` | Hysteria2 |
| `socks5pt` | SOCKS5 |
| `otpt` | Otter 独立侧车 |

Snell 默认使用 v6；通过 `sn_version=5` 可选择 v5。Snell v6 客户端需要支持对应版本，Mihomo 内核需 1.19.34 或以上。

Argo 通过 `argo=vlpt` 启用，本地监听端口由 `argo_pt` 指定。MTProxy 使用独立的 `mtpt` 端口变量。

## 一键配置

安装并创建 Reality、Hysteria2 节点：

```bash
vlrt=2083 hypt=11443 name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh) ins
```

已经安装时直接追加：

```bash
tupt=10443 name='HK' sbm ins
```

`ins` 保留已有节点并追加；`rep` 按本次参数替换现有节点。需要重建时先确认现有节点及备份：

```bash
vlrt=2083 hypt=11443 name='HK' sbm rep
```

| 参数 | 用途 |
|---|---|
| `name` | 节点显示名前缀 |
| `uuid`、`passwd` | 指定 UUID 或密码；留空自动生成 |
| `vl_sni`、`tu_sni`、`hy_sni` | 对应协议使用的 SNI |
| `server_ip`、`direct_host` | 分享链接使用的公网地址或域名 |
| `reality_private`、`reality_public` | 固定 Reality 密钥对，需要同时提供 |
| `net_tune=0` | 关闭自动网络调优 |
| `socks5_username`、`socks5_password` | SOCKS5 用户名和密码 |

NAT 主机需要在服务商面板映射所用 TCP/UDP 端口。通过代理或 WARP 出网时，应确认分享链接使用的是可入站地址。

## 日常管理

```bash
sbm                  # 交互菜单：安装/更新、节点、重启和全局设置
sbm list             # 查看节点与分享链接
sbm add --protocol reality --port 24483  # 添加 Reality 节点
sbm status           # 查看运行状态
sbm doctor           # 只读诊断
sbm logs             # 查看核心日志
sbm core             # 安装或更新核心组件并重建配置
sbm restore          # 从本地快照恢复
sbm delall           # 删除全部节点
sbm un               # 卸载本管理器
```

管理器项目更新和服务重启也可从交互菜单执行。恢复前先查看当前状态及可用快照；操作失败时按照终端给出的恢复路径处理。`delall`、`rep` 和 `un` 会改变现有部署。

## 固定 Worker 订阅

使用 [sub-worker](https://github.com/famintt/sub-worker) 提供固定订阅入口。先在 Worker 中配置读取和设备上报凭据，再在创建节点时加入：

```bash
vlrt=2083 name='HK' sub=1 sub_mode=worker sub_domain='https://sbsub.example.com' sub_machine='hk1' sub_read_token='<独立读取凭据>' sub_report_token='<独立上报凭据>' sbm ins
```

`sub_domain` 使用 HTTPS Worker 根地址；`sub_machine` 是稳定的机器别名，建议使用小写字母、数字和连字符。读取和上报使用两个不同的凭据；Mihomo Manager 要求 URL-safe 随机值且至少 22 位。

```bash
sbm sub url          # 显示或生成订阅地址
sbm sub status       # 查看订阅状态及可用格式
sbm sub              # 输出 Base64 订阅
sbm sub stop         # 停止本地订阅服务
```

单机地址为 `/sub/<machine>/<READ_TOKEN>`，合并地址为 `/sub/<READ_TOKEN>`。订阅格式与客户端支持有关：Snell 使用支持该协议的客户端，Otter 使用对应客户端或兼容格式。Worker 的手工覆盖内容优先时，需要在管理端核对。

临时订阅使用 `sub=1 sub_mode=temp`，会启动本地静态服务和临时隧道；临时域名可能变化。

### Sub-Store 直报

```bash
vlrt=2083 name='HK' sub=1 sub_mode=substore sub_domain='https://substore.example.com' sub_api=cloudflare sub_machine='hk1' sub_token='<Sub-Store管理凭据>' sbm ins
```

`sub_api=official` 使用官方 API；`sub_api=cloudflare` 使用 Cloudflare-native API。建议每台机器使用独立订阅名。`sub_target` 可选 `SingBox`、`ClashMeta` 或 `auto`，按后端和客户端支持选择。

## CDN 与 Argo

CDN 连接地址和回源域名分别配置：`cdn_host:cdn_port` 是客户端连接的边缘地址，`ws_cdn_sni` 是用于 SNI/Host 的真实回源域名。`wspt` 是服务器监听及回源端口；使用非默认回源端口时，需要在 Cloudflare 配置对应的 Origin Rule。

`cert=self` 配合 Cloudflare Full；`cert=custom` 配合 Full (Strict) 和有效源站证书。 自定义证书可通过 `cert_b64`、`key_b64` 传入，在线生成器可从 PEM 内容生成参数；也支持已上传文件的 `cert_path`、`key_path`。

创建 Argo 节点：

```bash
argo=vlpt argo_pt=18080 name='HK' sbm ins
```

| 参数 | 用途 |
|---|---|
| `argo=vlpt`、`argo_pt` | 启用 Argo 并指定本地端口 |
| `agn`、`agk` | 固定隧道域名与 Token；临时隧道留空 |
| `argo_cdn_host`、`argo_cdn_port` | 可选的客户端边缘连接地址及端口 |

固定隧道需要同时配置域名和 Token；临时隧道由服务分配域名。优选地址仅控制客户端连接入口，SNI 和 Host 仍应使用隧道域名。部署后用 `sbm list` 获取最终链接。

## Otter

Otter 由独立侧车进程提供，使用专用客户端连接：

```bash
otpt=24444 ot_sni=www.apple.com ot_quic=1 name='HK' sbm ins
sbm list
```

`ot_quic=1` 同时开放同端口 UDP/QUIC，`0` 仅使用 TCP。需要指定对外地址时设置 `ot_advertise`。复制生成的 `otter://` 邀请链接到兼容客户端，例如：

```bash
otter-client run --link 'otter://...' --socks-listen 127.0.0.1:1080
```

## MTProxy

MTProxy 使用独立的 `mtp` 命令和工作目录：

```bash
mtpt=20086 bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
mtp info
mtp restart
mtp un
```

`mtpt` 指定监听端口；可选 `mtp_domain` 指定伪装域名、`mtp_secret` 指定 32 位十六进制密钥、`mtp_ip_mode=v4|v6|dual` 指定监听模式。`mtp info` 输出 Telegram 连接链接。卸载节点管理器和卸载 MTProxy 分别执行。

## 文件与界面部署

管理数据、配置、证书、日志和快照位于 `/usr/local/etc/singbox-manager/`，项目模块位于 `/usr/local/lib/singbox-manager/`。保留节点和密钥时，应一起备份状态、设置、证书及对应恢复材料。

网页生成器位于 `interface/`。修改 `interface/index.html` 后执行 `python3 interface/build.py`，再进入该目录运行 `npx wrangler deploy`，或将 `worker.js` 部署到 Cloudflare Workers。自定义 Worker 名称和域名在 `interface/wrangler.toml` 配置。
