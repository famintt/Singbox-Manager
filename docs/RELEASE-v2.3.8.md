# Singbox Manager v2.3.8

本次更新基于 `v2.3.7` 的提交 `c71f24f`。把“最新 Release tag 发现”统一为一处共享实现：`curl`、`wget`、`git` 三个工具任意一个可用即可工作，不再要求必须安装 curl 或 git；管理器自身版本与 cloudflared 最新版本走同一套逻辑。全程不调用 GitHub REST/GraphQL API。

## 使用变化

- 新增共享 helper `github_latest_release_tag <owner> <repo> <tag-regex>`（位于 `lib/io.sh`），依次尝试三种只读公开方式，任一成功即返回：
  1. `curl -w '%{url_effective}'` 跟随 `https://github.com/<owner>/<repo>/releases/latest` 的公开重定向，解析 `/releases/tag/<tag>`；
  2. `wget -S --spider` 读取响应头中的 `Location:`，再解析 `/releases/tag/<tag>`；
  3. `git ls-remote --tags --refs` 读取标签并按版本排序取最新。
- `latest_release_tag`（管理器自身版本发现）与 `cloudflared_latest_tag`（cloudflared 最新版本发现）都改为调用该 helper，行为与 xray-manager、Mihomo-Manager 一致。三者全部不可用时沿用原报错（`无法获取合法目标版本，请设置 SBM_UPDATE_VERSION=vX.Y.Z。`）。
- 版本号：`v2.3.8`。

## 升级与校验

请先备份 `/usr/local/etc/singbox-manager/`，妥善保管其中的密钥和证书。在维护窗口中，将同一版本的四个发布文件下载到同一目录，以 root 执行以下命令。`SBM_LOCAL_BUNDLE` 指定本地管理器安装包。`sbm core` 会下载或更新固定内核、重新生成配置并重启服务，需要可用的下载源。

```bash
sha256sum -c install.sh.sha256 && sha256sum -c checksums.txt && \
  SBM_LOCAL_BUNDLE="$PWD/singbox-manager-v2.3.8.tar.gz" bash install.sh status
```

确认状态显示 `2.3.8` 后运行以下命令，使配置变化生效并检查结果。

```bash
sbm core && sbm doctor && sbm status --json
```

保留现有节点时请避免使用 `rep`，该命令会清空节点并按环境变量重建。若需回退，请使用升级前保存的同一代安装包、安装脚本和数据备份。`sbm restore` 仅恢复最近一次数据备份，管理器版本需单独恢复。

| 发布文件 | SHA-256 |
| --- | --- |
| `singbox-manager-v2.3.8.tar.gz` | `2292252bb4f27cfd4009c96e23d4e4db2542085801196d7219a2aafe236de083` |
| `install.sh` | `6d9c6962b832d91ea3f0ddcca4acfea57e0b05c423f8495857843e23b4da532a` |
| `checksums.txt` | `bc6286ddc1615401836cad68df3171cda74fb1753a4913625cadda4972f0deeb` |
| `install.sh.sha256` | `3b8d8c5be03f1b879d7458f01721e291c1bc08a8e6efe6d856a2e9b61fb4fb09` |

发布时请同时上传 `checksums.txt` 和 `install.sh.sha256`，保留原文件名。GitHub 自动生成的源码压缩包不能代替管理器安装包。

## 本地验证

以下验证均在 WSL2 Debian 13（x86_64）中完成。

- `shellcheck -x -S error install.sh lib/*.sh scripts/*.sh tests/*.sh` 通过（退出码 0）；全部脚本 `bash -n` 语法检查通过。
- `bash scripts/check-version.sh --tag v2.3.8` 通过：版本号、模块清单、`interface/worker.js` 同步、发布包摘要、`install.sh.sha256` 与 `dist/checksums.txt` 一致。
- `tests/smoke.sh` 474 项通过 / 0 项失败（新增 3 条：`wget` 回退解析 tag、`git` 回退取最新 tag、`cloudflared_latest_tag` 在无 curl 时走 `wget`；原 `git ls-remote` 断言改为检查共享 helper）。
- `tests/admin-regressions.sh`、`tests/update-transactions.sh`、`tests/cloudflared-regressions.py`（13 项）、`tests/dependency-regressions.sh` 均通过。
