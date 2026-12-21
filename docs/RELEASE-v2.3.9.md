# Singbox Manager v2.3.9

本次更新基于 `v2.3.8` 的提交 `177bb6a`。把 Reality TLS SNI 的默认值、候选列表与界面提示改为冷门大学/地区机构域名（参考 onebox 的 SNI 候选），替换原来的公共 CDN/开发者站（如 pypi.org、deb.debian.org、crates.io 等）。只读公开探测与版本发现逻辑不变，全程不调用 GitHub REST/GraphQL API。

## 使用变化

- `sni_candidates()` 候选由 9 个改为 onebox 教育网（edu）类 12 个：`www.sinet.ad.jp、www.osaka-u.ac.jp、www.kyushu-u.ac.jp、www.nus.edu.sg、www.hku.hk、www.hkust.edu.hk、www.polyu.edu.hk、www.cmu.edu、www.waikato.ac.nz、www.ncku.edu.tw、www.ncu.edu.tw、www.ethz.ch`。
- 默认 SNI（`DEFAULT_REALITY_SERVER`、`DEFAULT_TLS_SERVER`）由 `pypi.org` 改为 `www.waikato.ac.nz`；`--sni auto` 自动检测失败时回退到 `$DEFAULT_TLS_SERVER`，提示文案改为「自动检测失败，建议使用 ${DEFAULT_TLS_SERVER}」。
- `interface/index.html`：SNI 候选列表（`SNI_LIST`）同步为上述 12 个域名；提示改为「Reality 留空自动检测；其他协议 www.waikato.ac.nz」；占位提示改为「留空默认 www.waikato.ac.nz；输入 auto 自动检测」。
- 版本号：`v2.3.9`。

## 升级与校验

请先备份 `/usr/local/etc/singbox-manager/`，妥善保管其中的密钥和证书。在维护窗口中，将同一版本的四个发布文件下载到同一目录，以 root 执行以下命令。`SBM_LOCAL_BUNDLE` 指定本地管理器安装包。`sbm core` 会下载或更新固定内核、重新生成配置并重启服务，需要可用的下载源。

```bash
sha256sum -c install.sh.sha256 && sha256sum -c checksums.txt && \
  SBM_LOCAL_BUNDLE="$PWD/singbox-manager-v2.3.9.tar.gz" bash install.sh status
```

确认状态显示 `2.3.9` 后运行以下命令，使配置变化生效并检查结果。

```bash
sbm core && sbm doctor && sbm status --json
```

保留现有节点时请避免使用 `rep`，该命令会清空节点并按环境变量重建。若需回退，请使用升级前保存的同一代安装包、安装脚本和数据备份。`sbm restore` 仅恢复最近一次数据备份，管理器版本需单独恢复。

| 发布文件 | SHA-256 |
| --- | --- |
| `singbox-manager-v2.3.9.tar.gz` | `d6f1caeb303f25c2a0663e1d247dab12d52c6262d55c30f44f093f4d769f1b2b` |
| `install.sh` | `3cc1a7801044fec06fc3b301865952412d9783ed8f02b10e8c99980e99e16132` |
| `checksums.txt` | `a88fb6c047929ae8012866f456001e8782779c56aa25e292e6b5e47c80ba5094` |
| `install.sh.sha256` | `c0d80441665f8ec4a396a8515ee4caac648587fa9e90275efc21bcddd40dba4e` |

发布时请同时上传 `checksums.txt` 和 `install.sh.sha256`，保留原文件名。GitHub 自动生成的源码压缩包不能代替管理器安装包。

## 本地验证

以下验证均在 WSL2 Debian 13（x86_64）中完成。

- `shellcheck -x -S error install.sh lib/*.sh scripts/*.sh tests/*.sh` 通过（退出码 0）；全部脚本 `bash -n` 语法检查通过。
- `bash scripts/check-version.sh --tag v2.3.9` 通过：版本号、模块清单、`interface/worker.js` 同步、发布包摘要、`install.sh.sha256` 与 `dist/checksums.txt` 一致。
- `tests/smoke.sh` 477 项通过 / 0 项失败（新增 3 条：`sni_candidates` 含大学域名且不含 pypi.org、默认 SNI 常量、interface 列表同步）。
- `tests/sni-regressions.sh`、`tests/admin-regressions.sh`、`tests/update-transactions.sh`、`tests/dependency-regressions.sh`、`tests/cloudflared-regressions.py`（13 项）均通过。
