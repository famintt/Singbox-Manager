# Singbox Manager v2.3.7

本次更新基于 `v2.3.6` 的提交 `a66a9c9`。重点把项目更新与 cloudflared 最新版发现从“必须安装 git”改为“跟随公开 Release 网页重定向（`releases/latest`），失败再回退 git 协议”，未安装 git 的机器也能通过菜单 1 更新到最新版本；全程不调用 GitHub REST/GraphQL API。

## 使用变化

- `latest_release_tag` 与 `update_script` 的默认版本发现改为先请求 `https://github.com/<owner>/<repo>/releases/latest` 的公开重定向（`curl -w '%{url_effective}'`），解析 `/releases/tag/vX.Y.Z`；只接受 `vX.Y.Z` 形式的 tag。未安装 git 的机器不再报“未安装 git”，菜单 1 可以正常发现并更新到最新版本。
- 重定向请求失败时回退到原有的 `git ls-remote --tags` 发现；两条路径都不可用时，`update_script` 沿用原报错“无法获取合法目标版本，请设置 SBM_UPDATE_VERSION=vX.Y.Z。”。
- `cloudflared_latest_tag` 同样优先使用 `cloudflared/releases/latest` 网页重定向发现最新版本，失败再回退 git 协议；`CLOUDFLARED_CHANNEL=latest` 的固定版本回退提示由“网络或 git 不可用”改为“网络不可用”。
- 版本号：`v2.3.7`。

## 升级与校验

请先备份 `/usr/local/etc/singbox-manager/`，妥善保管其中的密钥和证书。在维护窗口中，将同一版本的四个发布文件下载到同一目录，以 root 执行以下命令。`SBM_LOCAL_BUNDLE` 指定本地管理器安装包。`sbm core` 会下载或更新固定内核、重新生成配置并重启服务，需要可用的下载源。

```bash
sha256sum -c install.sh.sha256 && sha256sum -c checksums.txt && \
  SBM_LOCAL_BUNDLE="$PWD/singbox-manager-v2.3.7.tar.gz" bash install.sh status
```

确认状态显示 `2.3.7` 后运行以下命令，使配置变化生效并检查结果。

```bash
sbm core && sbm doctor && sbm status --json
```

保留现有节点时请避免使用 `rep`，该命令会清空节点并按环境变量重建。若需回退，请使用升级前保存的同一代安装包、安装脚本和数据备份。`sbm restore` 仅恢复最近一次数据备份，管理器版本需单独恢复。

| 发布文件 | SHA-256 |
| --- | --- |
| `singbox-manager-v2.3.7.tar.gz` | `f6ff8a71b035456f8fbbcd28d70b164b388e736b7c9fc0008e421d10c30c736c` |
| `install.sh` | `207ffc9015e10361d490764ee279a53a4feaf82bbcb5895bef9f447614102acc` |
| `checksums.txt` | `db76164bc72f1b95e528b200a1f9caca5870956ace3fca96ad4a69438f36eeef` |
| `install.sh.sha256` | `1c17942fd0f121c37c0493e8842f7dabf148deb0b856fc84bcd7d50c50124bf6` |

发布时请同时上传 `checksums.txt` 和 `install.sh.sha256`，保留原文件名。GitHub 自动生成的源码压缩包不能代替管理器安装包。

## 本地验证

以下验证均在 WSL2 Debian 13（x86_64）中完成。

- `shellcheck -x -S error install.sh sb.sh mtp.sh lib/*.sh scripts/*.sh tests/*.sh` 通过（退出码 0）；全部脚本 `bash -n` 语法检查通过。
- `bash scripts/check-version.sh` 通过：版本号、模块清单、README 链接、`interface/worker.js` 同步、发布包摘要、`install.sh.sha256` 与 `dist/checksums.txt` 一致。WSL 原生文件系统上构建的可复现包摘要为 `f6ff8a71b035…`，未压缩 tar 摘要为 `ed2171d74bfa46b35c696e3119f3319967a2cff8c4c9ae366aee4e50ec5bfb25`。
- `tests/smoke.sh` 471 项通过 / 0 项失败（新增 4 条：`latest_release_tag` 跟随 `releases/latest` 网页重定向并解析 tag、重定向失败后仍回退 git 协议、`update_script` 不再硬性要求 git、`cloudflared_latest_tag` 在无 git 时走网页重定向）。
- `tests/admin-regressions.sh`、`tests/update-transactions.sh`、`tests/cloudflared-regressions.py`（13 项）、`tests/dependency-regressions.sh` 均通过。
- 未对公网 GitHub 重定向或 cloudflared 最新版本发现做联网实测（本地仅用桩函数验证解析逻辑）。
