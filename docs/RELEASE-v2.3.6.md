# Singbox Manager v2.3.6

本次更新基于 `v2.3.5` 的提交 `dcc3c02`，继续使用固定版本 `sing-box 1.14.0`。重点修复慢机启动误判、`sing-box check` 超时、Cloudflare 临时隧道 429 秒退、BusyBox `setpriv` 假通过和慢机数据面就绪窗口偏短问题，并补齐 Snell 入站的 TCP 选项。

## 使用变化

- 安装与运行脚本的 `run_bounded` 默认超时从 30s 提高到 60s（上限仍为 120s），避免慢机或高负载下 `sing-box check` 超过 30s 被误判失败；可用 `SBM_RUNTIME_TIMEOUT` 覆盖。
- 服务启动前的配置检查（systemd `ExecStartPre` / OpenRC `start_pre`）使用统一超时，默认 60s。可用 `SBM_CHECK_TIMEOUT` 独立设置（未设置时跟随 `SBM_RUNTIME_TIMEOUT`，有效范围 1–600，非法值回退 60）。
- 数据面就绪探测 `await_tcp_ports` 默认由 3 次×1s 调整为 60 次、间隔 1s，可用 `SBM_READINESS_RETRIES`、`SBM_READINESS_INTERVAL` 调整（间隔可带小数）。低配慢机（如 128MB Alpine aarch64）进程存活后约 18–20s 才监听，60 次窗口可覆盖此类启动延迟。端口较多时按每批 16 个并行探测，最后一轮失败后不再额外等待；`verify_data_plane_ready` 不再硬编码 3 次重试，上述环境变量在其调用路径中生效。
- 服务启动后的存活等待由固定 3 次×1s 调整为默认最多检查 15 次、间隔 1s，可用 `SBM_START_WAIT_RETRIES`、`SBM_START_WAIT_INTERVAL` 调整。
- 临时 Argo 隧道与订阅临时隧道在 `cloudflared` 进程快速退出（典型为 HTTP 429 限流）时，默认最多额外重试 2 次（共 3 次尝试），退避时间为 `4s × 当前尝试序号`（4s、8s）。`SBM_ARGO_QUICK_RETRIES`（0–99，默认 2）和 `SBM_ARGO_QUICK_BACKOFF`（1–999，默认 4）可调整。若进程仍存活但 60s 内未产出/发布域名，则不重试，避免重复注册占用额度。
- 临时隧道失败时从日志提取最后一条相关错误作为原因，429 限流会明确标记为“Cloudflare 临时隧道注册被限流（HTTP 429）”；watchdog 超时告警也会附带该原因。
- 临时域名轮询间隔可用 `SBM_ARGO_DOMAIN_POLL`（正整数，默认 1）和 `SBM_ARGO_DNS_POLL`（默认 2，可带小数）调整。
- Snell 入站补齐 `tcp_fast_open` 与 `tcp_keep_alive` 字段，沿用全局 TCP 设置（默认 `true` / `30s`），与其他 TCP 入站及分享链接声明一致。
- 非 systemd 启动路径新增真实 `setpriv` 能力探测：实际执行一次 `--reuid/--regid/--init-groups/--inh-caps/--ambient-caps/--no-new-privs` 探针，不再把 BusyBox 的同名 `setpriv` 误判为可用。依赖检查失败时 `ensure_dependencies` 会安装 `util-linux`；OpenRC 单元和独立启动路径使用探测通过的可执行文件绝对路径，探测失败时明确报错。
- 发布构建脚本 `scripts/build-release-bundle.sh` 支持 `--refresh`：重建发布包后自动把新的包摘要写回 `install.sh` 的 `PACKAGE_SHA256` 并重算 `install.sh.sha256`；不传该参数时保持 `install.sh` 不变。

## 升级与校验

请先备份 `/usr/local/etc/singbox-manager/`，妥善保管其中的密钥和证书。在维护窗口中，将同一版本的四个发布文件下载到同一目录，以 root 执行以下命令。`SBM_LOCAL_BUNDLE` 指定本地管理器安装包。`sbm core` 会下载或更新固定内核、重新生成配置并重启服务，需要可用的下载源。

```bash
sha256sum -c install.sh.sha256 && sha256sum -c checksums.txt && \
  SBM_LOCAL_BUNDLE="$PWD/singbox-manager-v2.3.6.tar.gz" bash install.sh status
```

确认状态显示 `2.3.6` 后运行以下命令，使配置变化生效并检查结果。

```bash
sbm core && sbm doctor && sbm status --json
```

保留现有节点时请避免使用 `rep`，该命令会清空节点并按环境变量重建。若需回退，请使用升级前保存的同一代安装包、安装脚本和数据备份。`sbm restore` 仅恢复最近一次数据备份，管理器版本需单独恢复。

| 发布文件 | SHA-256 |
| --- | --- |
| `singbox-manager-v2.3.6.tar.gz` | `58d21f3976da41f3842878e1a7a418262b3a447e63d2d91eb89fee6d8373f454` |
| `install.sh` | `c589e3b423963db8bb1a9c0f0d41a8f81842e469f14394e240c0b34c213f18a2` |
| `checksums.txt` | `17794f2b81167286db50bdc3ce7f587bb7950496b41a6635e60bc13a8e98aca5` |
| `install.sh.sha256` | `1fff75c86efa9511ab043b402eda8a82fbe15859583f29fffdbaba3005825276` |

发布时请同时上传 `checksums.txt` 和 `install.sh.sha256`，保留原文件名。GitHub 自动生成的源码压缩包不能代替管理器安装包。

## 本地验证

以下验证均在 WSL2 Debian 13（x86_64）与 Docker 隔离容器中完成。

- `shellcheck -x -S error install.sh sb.sh mtp.sh lib/*.sh scripts/*.sh tests/*.sh` 通过（退出码 0）；全部脚本 `bash -n` 语法检查通过。
- `bash scripts/check-version.sh --tag v2.3.6` 通过：版本号、模块清单、README 链接、`interface/worker.js` 同步、发布包摘要、`install.sh.sha256` 与 `dist/checksums.txt` 一致。WSL 原生文件系统上两次构建得到相同摘要（`58d21f39…`），未压缩 tar 摘要为 `f81078e3d88bcc5d8057f641ed2a73f8dee8a0617db181286841b1ddc9bdb653`。
- `bash tests/run-upgrade-local.sh` 全量通过：`tests/smoke.sh` 467 项通过 / 0 项失败；配置回归 20 组；`runtime-transactions` 46 项；`update-transactions` 全部检查；`delete-transactions` 45 项；`frontend-regressions.cjs` 18 项；`cloudflared-regressions.py` 13 项；Otter 退役 12 个场景；其余依赖、权限、SNI、调优、watchdog、UDP 就绪、Argo 发布等回归均通过。
- 与本次改动直接相关的 `watchdog-helper-guard.sh`（15 个 helper 均有定义）、`watchdog-runtime-regressions.sh`、`udp-readiness-regressions.sh`、`argo-publication-regressions.sh`、`tuning-regressions.sh`、`config-regressions.sh`、`smoke.sh` 均通过；其中 Snell 入站配置额外用真实 `sing-box 1.14.0` 执行 `sing-box check`，携带 `tcp_fast_open` / `tcp_keep_alive` 时校验通过（退出码 0）。
- `tests/dependency-regressions.sh` 通过：覆盖非 systemd 缺少 `setpriv`、BusyBox 式 `setpriv`（不识别 `--reuid` 等参数）被拒绝、`ensure_dependencies` 触发 `util-linux` 安装后探测恢复通过；`runtime-transactions.sh` 46 项通过，含 `service-nohup-dead` 真实经探测路径启动。
- `tests/protocol-live.sh` 使用真实 `sing-box 1.14.0` 内核通过 43 项，失败 0 项，跳过 1 项（内核不支持 Snell v5 出站），HTTP 请求 20 次。
- 容器矩阵：`mgr-1215:debian`（Debian 13）、`mgr-1215:alpine`（Alpine 3.25，BusyBox v1.38）、`famintt-test-ubuntu:final`（Ubuntu 24.04）三个 x86-64 镜像各完成两轮全新容器内的哈希校验、管理器安装与状态读取，均返回版本 `2.3.6`；三个镜像内的 `tests/smoke.sh` 均为 467 项通过 / 0 项失败（无外网容器中 DoH 不可达的 fail-open 用例按设计跳过），Alpine 镜像内 `tests/dependency-regressions.sh` 通过。
- 容器与 WSL2 共用同一内核，未模拟各发行版的完整 systemd / OpenRC 开机流程；未对公网 Cloudflare 429 限流、真实 Argo 隧道或公网 Reality 握手做联网验证。
