# Singbox Manager v2.3.10

本次更新基于 `v2.3.9` 的提交 `e6dd227`。修复实机测试暴露的进程识别与重复卸载问题（Alpine / gcompat 环境下）。

## 修复

- `pid_matches_binary`：Alpine gcompat（ELF 加载器 `/lib/ld-musl-*.so.1` 等）下 `sing-box` 的 `/proc/<pid>/exe` 指向加载器，旧逻辑恒判不匹配，`kill_pid_file` 因而跳过终止、留下孤儿进程。现在当 exe 为 `ld-linux*.so*` / `ld-musl*.so*` 时，回退读取 `/proc/<pid>/cmdline`，任一 argv 元素精确等于目标程序路径即认定匹配。
- `port_owner_name`：`ss -p` 在 gcompat 下显示进程 comm 为 `ld-musl-aarch64`，旧逻辑误判占用者。现在当进程名以 ld-linux/ld-musl 开头时，按 ss 行中的 pid 读取 `/proc/<pid>/cmdline`，从 `--argv0` 或 `--` 之后取真实程序的 basename。
- 卸载恢复包：已完成的 `uninstall-current`（`stage=completed`）在下一次卸载时自动归档为 `uninstall-prev-<时间戳>-<pid>` 并继续本次卸载，未完成（非 completed）的恢复包仍拒绝再次卸载。此前每次卸载完成后都会保留 `uninstall-current`，导致反复安装/卸载时第二次卸载在 `uninstall_snapshot` 处失败并留下残留。
- 版本号：`v2.3.10`。

## 升级与校验

请先备份 `/usr/local/etc/singbox-manager/`，妥善保管其中的密钥和证书。在维护窗口中，将同一版本的四个发布文件下载到同一目录，以 root 执行以下命令。`SBM_LOCAL_BUNDLE` 指定本地管理器安装包。`sbm core` 会下载或更新固定内核、重新生成配置并重启服务，需要可用的下载源。

```bash
sha256sum -c install.sh.sha256 && sha256sum -c checksums.txt && \
  SBM_LOCAL_BUNDLE="$PWD/singbox-manager-v2.3.10.tar.gz" bash install.sh status
```

确认状态显示 `2.3.10` 后运行以下命令，使配置变化生效并检查结果。

```bash
sbm core && sbm doctor && sbm status --json
```

保留现有节点时请避免使用 `rep`，该命令会清空节点并按环境变量重建。若需回退，请使用升级前保存的同一代安装包、安装脚本和数据备份。`sbm restore` 仅恢复最近一次数据备份，管理器版本需单独恢复。

| 发布文件 | SHA-256 |
| --- | --- |
| `singbox-manager-v2.3.10.tar.gz` | `bcdafabd3b7045ef8ec84b12ecc2d029b9afff65bba24f2b114f200192f4216d` |
| `install.sh` | `6143c8b82440cd762847dc5aa0ddeaf5d1af1771d636b5ebf2c4373cf5805e8a` |
| `checksums.txt` | `a2306fbe09594a76b0f9c36d5d6e8be6855685ffaf1472977393036d0b553d35` |
| `install.sh.sha256` | `f15dfb126a6dff2fd9e47a2d285cb6daa5344aff3c68334d131e20d4676f715d` |

发布时请同时上传 `checksums.txt` 和 `install.sh.sha256`，保留原文件名。GitHub 自动生成的源码压缩包不能代替管理器安装包。

## 本地验证

以下验证均在 WSL2 Debian 13（x86_64）中完成。

- `shellcheck -x -S error install.sh lib/*.sh scripts/*.sh tests/*.sh` 通过（退出码 0）；全部脚本 `bash -n` 语法检查通过。
- `bash scripts/check-version.sh --tag v2.3.10` 通过：版本号、模块清单、`interface/worker.js` 同步、发布包摘要、`install.sh.sha256` 与 `dist/checksums.txt` 一致。
- `tests/smoke.sh` 479 项通过 / 0 项失败（新增 ELF 加载器 exe 回退识别回归）。
- `tests/uninstall-regressions.sh` 通过（新增 reuse 用例：completed 备份自动归档后卸载成功并生成新恢复包；未完成备份仍拒绝）。
- `tests/runtime-transactions.sh`（46 项）、`tests/dependency-regressions.sh`、`tests/update-transactions.sh` 通过。
