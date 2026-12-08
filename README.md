# Singbox Manager (sbm)

面向 Linux 服务器的 sing-box 管理工具，用于安装/更新内核、配置节点、生成分享链接并管理服务。支持 VLESS+Vision+Reality、Snell、WS-TLS、AnyTLS、TUIC、Hysteria2、Argo 和 SOCKS5，并提供独立的 MTProxy 管理脚本。在线命令生成器：<https://sbm.1733.dpdns.org>。

## 用法

### 安装

```bash
bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
sbm
```

没有 curl 时可使用 wget：

```bash
bash <(wget -qO- https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
```

### 添加节点

首次安装可用端口变量启用协议；之后用 ins 追加节点，或用 rep 清空并重建节点：

```bash
vlrt=2083 hypt=2082 name='HK' bash <(curl -fsSL https://github.com/famintt/Singbox-Manager/releases/latest/download/install.sh)
vlrt=2083 hypt=2082 name='HK' sbm ins
vlrt=2083 hypt=2082 name='HK' sbm rep
```

端口变量：vlrt（VLESS Reality）、snpt（Snell）、wspt（WS-TLS）、tupt（TUIC）、anypt（AnyTLS）、hypt（Hysteria2）、socks5pt（SOCKS5）。Argo 使用 argo=vlpt 和可选 argo_pt；name 设置节点名前缀。

### 常用命令

```bash
sbm             # 交互菜单：添加、查看、删除、重启、更新与卸载
sbm list        # 查看节点和分享链接
sbm status      # 查看服务状态
sbm sub         # 输出订阅
sbm restore     # 恢复最近一次备份
sbm un          # 卸载
```

MTProxy 使用独立的 mtp 命令管理。
