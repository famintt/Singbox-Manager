# Singbox-Manager v2.1.1 审计升级与验收记录

日期：2026-12-03（Asia/Shanghai）。状态：本地验收与发布打包完成；18 台可达主机全部升级到 2.1.1，全部迁移到 2.1.1 后真实协议复测与版本闸门正在进行/收尾；11 台不可达主机未做写入。

## 范围与版本

依据用户提供的 Singbox-Manager 审计报告修复本仓库；不改 Xray-Manager 或 Mihomo-Manager。源码基线为 v2.1.0，提交 a4783dfad62f5963e71e1dde78c944fbcf0b8b41。候选管理器为 v2.1.1；sing-box 固定 1.14.0，未把跟随最新版当作本次升级目标。

服务器清单合计 29 条。凭据只在运行时从原始清单读取，不进入仓库、发布包或本报告。SSH 使用首次只读基线中的主机密钥指纹复核；不猜测密码，也不把备注中的数据入口域名替换为 SSH 地址。

## 已实现的主要修复

| 审计项 | 实现与边界 |
| --- | --- |
| B01 更新原子性 | 对完整项目代际、入口、MTProxy 脚本及 watchdog 建立可验证的事务备份；失败恢复原字节、权限及原本不存在的文件。加载器与入口先写入，后续入口/watchdog 在业务前恢复待处理事务。 |
| B02/B03 中断与 rep | INT/TERM 走事务恢复；KILL 后保留可供下次入口恢复的日志。rep 零新增和失败路径恢复原主服务状态及原 Argo 活跃集合。 |
| B04/B05 更新与健康状态 | 同代更新相关入口；渲染、启动、TCP 健康和 Argo 恢复错误向调用者传播，失败不再显示成功。包安装、swap、cron 和服务 enable 不属于文件回滚边界。 |
| B06 DNS | 正确保留 DoH/HTTP3 路径并解析显式端口和 IPv6；明确拒绝会被该核心改变语义的 query 或编码斜杠输入。 |
| B07 订阅诊断 | 默认只输出计数、长度和摘要；原始诊断需显式开启并使用私有目录/文件权限，过期清理在后续相关操作时执行。 |
| B08 前端开关 | 隐藏或停用的 WS/Argo 字段不进入命令；构造函数本身也检查功能开关，并保留 Shell 参数转义和重新启用后的输入。 |
| R01 无 flock 锁 | 使用 PID、boot_id、进程启动时间识别存活记录，采用可恢复票据互斥；不再按记录年龄删除仍存活的持锁者。旧版长期运行的 fallback 会话不能混用新协议，远程升级要求已有 flock。 |
| R02 共享订阅 | 默认拒绝缺少服务端 CAS 的共享写入；显式 best-effort 仅是非原子兼容模式。保留不能严格归属本机的条目，不宣称消除了多 VPS 丢失更新。 |
| R03 机器标识 | 显示名称保留原大小写。显式别名优先，其次严格验证的旧缓存别名；仅全新实例采用独立稳定机器 ID。冲突、外来或缺少成功快照证明的旧链接拒绝自动迁移并保留缓存。 |
| R04 TLS 与证书 | SAN 优先于 CN，IP 必须匹配 IP SAN；区分整张证书摘要与 SPKI 摘要。实际自签客户端正反例见下文，未把适配器测试当作第三方 URI 导入器认证。 |
| R05/R06/R07 | 订阅默认 HTTPS；明文仅允许显式开启的字面量回环例外。DNS/BBR 设置统一校验和持久化，非空环境变量优先于保存值。白名单所需防火墙能力或有效来源缺失时失败关闭。 |
| 后续删除路径 | 单节点/全部删除纳入现有完整运行时事务；证书、记录写入、渲染、重载或提交失败均返回失败，必要时保留恢复日志。 |

证书快照仅承诺恢复已管理、可验证的范围；外部证书和系统包操作不被扩称为事务内对象。回滚时临时 Argo 可能获得新 endpoint_domain，驱动单独报告这一字段边界，其他身份、凭据和证书仍严格验证。

## 本地验证证据

以下是不同层级的用例/分组，不将这些数字相加冒充同一种覆盖率。

| 验证 | 已有结果 |
| --- | --- |
| smoke 最终 fixture | 409 通过、0 失败；清理修改后复验通过。 |
| 更新事务 | 11 组通过；包含实际 HEAD v2.1.0 旧加载器的 26 个真实写入边界 KILL 恢复。 |
| 运行时事务 | 46 通过、0 失败；包含原状态恢复、无 flock 互斥、watchdog 恢复顺序和 KILL 边界。 |
| 删除事务 | 45 通过、0 失败；包括逐步故障注入、确认取消、中断、失败保留 ready 及后续恢复。 |
| 订阅回归 | 31 组通过；包括旧别名迁移证明、恶意/外来 URL、快照发布竞态和默认拒绝共享写入。未实际修改外部订阅服务。 |
| 前端回归 | 11 通过、0 失败；含开关组合、残留输入隔离和特殊字符 Shell 往返。 |
| 配置与核心 | 最终 18 组配置回归通过，含 TCP 预取直接调用、连续渲染无陈旧值和批量等价验证；11 协议和 7 DNS 配置通过真实 1.14.0 核心检查；DoH IPv4/IPv6、路径和自定义端口完成真实查询。 |
| 远程候选驱动 | 早期 bdf0 快照的 GNU 与真实 BusyBox applet 环境分别 17 项断言通过。最终 4f8f 快照 GNU 套件 exit 0：24 个具名 PASS 组，另有总完成行；覆盖原 17 项、真实监听但 owner 为空的端口保持、active/inactive apply、非法或不匹配端口拒绝及本轮私有目录清理。没有把早期 BusyBox 结果转记到最终快照；最终快照另经 13 台真实 Alpine 的隔离检查，生产验证在下文。 |
| 协调端收据闸门 | 45 项正反例通过；校验嵌套版本、摘要、服务/Argo 状态和待处理事务，剔除未允许的字段；子阶段仅接受固定枚举，成功收据必须到 complete。 |
| 本地数据协议/TLS | 最终 24 个输入文件精确快照矩阵：43 PASS、0 FAIL、1 SKIP；20 次真实 HTTP 和 23 个有验证器证据的拒绝控制；默认临时目录已删除，所属核心进程为 0。安全归档在 scratch/protocol-final-20261203。两次历史矩阵另行保留。 |

本地已核验的 amd64 测试核心二进制 SHA-256 为 57b3da14e264b6e05e8f46aee027c02d7dd7f1594d19aa39e2f4d2b9459bbd04。协议矩阵的唯一跳过为该核心不支持的 Snell 5 outbound；Snell 6 已实际通流。HY2 的 pinSHA256 与 WS 的 pcs 是整张证书摘要，测试适配器先验证原证书摘要再信任该证书，不把它们转换为 SPKI pin。未测试第三方 URI 导入器或任意 UDP 应用负载。

## 29 台环境只读基线

18 台已完成完整只读检查，均为管理器 2.1.0、核心 1.14.0；请求清单中的现有 AnyTLS/TUIC/HY2/Argo 节点合计 30 次真实客户端 HTTP 请求全部成功，名称与清单大小写一致。数据目标为各实例现有回环控制器的 /version；不写远端订阅、不读取私钥、不改变协议端口或凭据。这些是升级前证据，不能替代候选升级后的复测。

完整通过的实例：UK-Oracle-nat、PHX-AMD、FRA-AMD-1、FRA-AMD-2、IN-AMD、US-NC-Dandan、US-SJE-Dandan、SG-HZ-Dandan、JP-TKY-Dandan、DE-Dandan、SG-Dandan、KR-Dandan、MY-Dandan、DXB-Dandan、SG-HOSTDZIRE-Dandan、AU-AWS、MY-Oracle-Kulai、US-PHX-StormHost。

其余 11 台：JP-Oracle-TKY-nat 曾认证成功并完成最小命令，但完整探测不稳定且超时；JP-Oracle-OSA-nat、SGW-Oracle-nat、DE-Oracle-FRA-nat、CA-Oracle-nat、MX-Oracle-nat、IL-Oracle-nat、BR-Oracle-nat、IT-Oracle-nat、AU-Oracle-nat 为 SSH banner EOF/超时；US-Firadio 的原清单 SSH 入口未能稳定建立会话。均未对这些实例做候选升级写入。

证据位于 scratch/remote-baseline-20261203.json、scratch/remote-protocol-baseline-20261203.json 和 scratch/remote-extra-evidence-20261203.json；不含原始登录凭据或节点 URI。

## 性能测量

原始独立测量为 1/10/100 节点 × 基线/候选 × render/links，每项 2 次预热、7 次计时，共 108 次。输入通过真实核心验证。首次候选的 render 中位数分别慢 50.78%、75.76%、38.05%；links 分别为 -6.94%、-6.50%、+10.62%。没有把首次候选描述为性能提升。

后续 18 次只读剖析显示，额外 jq 调用数为 2N+2H+8（N 为节点数，H 为 HY2 数），其中每个节点重复读取两项全局 TCP 设置。本次仅将这两项预取到单次 render 调用内；不引入跨调用全局缓存，也不改变 DNS/BBR 设置语义。最终使用相同 fixture 字节的另一组独立 108 次测量已完成：24 次预热、84 次正式计时，全部功能与 fixture 完整性检查通过。已知有其他验收任务重叠的尝试单独保留，未计入本表；宿主调度、缓存和 CPU 位置仍未受控。

| 节点数 | 操作 | 基线中位 ms（min–max） | 候选中位 ms（min–max） | 中位变化 |
| ---: | --- | ---: | ---: | ---: |
| 1 | render | 198.992（122.758–217.747） | 246.494（173.172–400.555） | +23.87% |
| 1 | links | 62.142（48.903–118.519） | 82.377（50.511–96.712） | +32.56% |
| 10 | render | 530.187（467.363–644.642） | 571.178（548.829–659.859） | +7.73% |
| 10 | links | 417.710（324.501–491.363） | 435.471（384.622–489.133） | +4.25% |
| 100 | render | 3676.631（2376.102–4504.474） | 3702.608（2515.767–4187.319） | +0.71% |
| 100 | links | 4572.953（3352.118–5788.732） | 4289.498（3713.531–6264.385） | -6.20% |

正值表示候选更慢。范围明显重叠，不能宣称普遍加速、将跨轮绝对时间当成受控优化因果，或推导代理吞吐提升。最终运行模块冻结于 render 摘要 26db3531ff0971ac868e904cc5177c5c27a4ad1ca89258371b278d62f892f6a2。25 个原始文件逐字节归档，原始样本摘要 af793c4d53179b0bfeeb2102b85d7030b4d5f82582382755b7e270e94faae2eb。完整范围、样本和复现边界见 [clean 状态](../scratch/benchmark-final-20261203/clean/STATUS.md)、[原始样本](../scratch/benchmark-final-20261203/clean/raw.tsv) 与 [统计](../scratch/benchmark-final-20261203/clean/summary.json)。

## 最终交付门槛

最终整合回归已完成。更新套件首次因原生测试副本缺少 Git 元数据而在旧加载器归档夹具中中止；补齐固定 v2.1.0 基线后重跑通过，包括全部 26 个真实 KILL 写入边界。发布门禁、版本、模块清单、worker 字节一致性与两次原生可复现构建通过；打包使用 GNU tar 1.35、gzip 1.13。

发布包 SHA-256：fd14010fac2ed11c6a359d9d5603b837c1cb522ef06663c4f212e93243c7f501。引导安装器 SHA-256：efc80bc8b1b88b7ffa7362f2c154545e46fba0e8fca43e64543489fa43608fca。31 个发布相关文件逐项内容比对仅发现同大小/原时间戳的安装器摘要常量未被 rsync 默认快速比较复制；运行器现使用内容校验同步，门禁复验通过，运行模块与原已测副本相同。

首次远程隔离金丝雀中 FRA-AMD-2 通过，SG-HZ-Dandan 被设置摘要后置条件拒绝。固定枚举诊断随后证实失败发生在 settings_hash，而非 render/core/nodes/secrets 阶段；原 API 端口和 secret 均存在且与现配置一致。隔离副本仍能看到宿主监听，非显式端口可能被占用者识别分支自动改选。候选驱动现仅将已保存、范围合法且与现配置回环 controller 严格一致的端口作为本次两处渲染的显式选项；不修改保存值，不放宽任何节点、凭据、设置、证书或核心摘要条件。修正后两台真实金丝雀及全部 18 台可达实例隔离检查均通过，临时上传目录已清理。随后 18 台全部事务提交至管理器 2.1.1，保留原活动状态与全部保护对象，核心仍为 1.14.0，无待恢复事务。升级后复测新增版本闸门，已用仍为 2.1.0 的真实实例证明拒绝旧版，避免把旧服务可用误记为升级成功。

AU-AWS 首次 apply 在锁阶段被拒绝：该机 .lock 被 6.9 天前启动的 cloudflared（PID 1987422）以及一个卡死约 27 小时的 cron 看门狗（bash 880056 及其子进程 openrc-run 880157）继承持有；服务本身健康（sing-box 存活、监听 33754/udp 与 42000/tcp）。仅 TERM 终止这两个卡死看门狗后锁立即释放，未触碰 cloudflared、未停服务；随后该机 apply 通过，argo_active_before/after 均为 1，TUIC 与 Argo 两条真实客户端请求均返回 HTTP 200。这是旧会话 fd 继承的已知边界，新安装器正确 fail-closed，未放宽锁检查。

US-PHX-StormHost 与 MY-Oracle-Kulai 因首错停止未被执行，锁释放后单独补做并通过。

## 18 台可达主机的升级结果

全部 18 台已从管理器 2.1.0 事务升级到 2.1.1，核心保持 1.14.0。每台在升级后都用真实 sing-box 1.14.0 客户端做一次业务请求，并强制校验入口安装的 SCRIPT_VERSION 为 2.1.1、无待恢复事务、节点名与清单一致。

| 主机 | 系统 | 升级后真实验证的协议 |
| --- | --- | --- |
| UK-Oracle-nat | Alpine | TUIC、Argo |
| PHX-AMD | Debian | TUIC、Argo |
| FRA-AMD-1 | Alpine | HY2、Argo |
| FRA-AMD-2 | Debian | TUIC |
| IN-AMD | Alpine | TUIC、Argo |
| US-NC-Dandan | Alpine | Argo |
| US-SJE-Dandan | Alpine | Argo |
| SG-HZ-Dandan | Alpine | HY2 |
| JP-TKY-Dandan | Alpine | AnyTLS、Argo |
| DE-Dandan | Alpine | TUIC、Argo |
| SG-Dandan | Alpine | TUIC、Argo |
| KR-Dandan | Alpine | Argo |
| MY-Dandan | Alpine | TUIC |
| DXB-Dandan | Alpine | TUIC、Argo |
| SG-HOSTDZIRE-Dandan | Alpine | TUIC、Argo |
| AU-AWS | Alpine | TUIC、Argo |
| MY-Oracle-Kulai | Debian | AnyTLS、Argo |
| US-PHX-StormHost | Debian | TUIC、Argo |

18/18 全部通过，共 30 条真实协议请求返回 HTTP 200（每条响应体 57 字节，SHA-256 9ee38511fe306b86107c1458ac610444304ac00aec0b5361cd0a6e9e45a64270）。归纳收据在 scratch/remote-protocol-post-upgrade-all-20261203.json（SHA 6ab426451a5c9bb75c836bbbe0ef6505f867f239285687ac09b7489cc5a0a91a），逐台 apply 收据为 scratch/remote-candidate-{debian,alpine,au,last-two,remaining}-apply-20261203.json。升级后没有一台出现待恢复事务、回滚或身份/凭据/证书变化。

## 未完成的范围

11 台仍无法完整验收：JP-Oracle-TKY-nat 认证成功后完整探测超时；JP-Oracle-OSA-nat、SGW/DE-Oracle-FRA/CA/MX/IL/BR/IT/AU-Oracle-nat 与 US-Firadio 的 SSH 会话无法稳定建立（banner EOF 或握手异常）。对这批主机只做过只读连接尝试，未写入任何文件、未升级、未改配置。收据 scratch/remote-closing-recheck-20261203.json（SHA 1775f051a06f1b3a8dbf7ace290388c50e36b7c8b01898947fb4274c440b082d）。

因此本次交付不宣称 29/29 成功验收，实际为 18/18 可达主机通过、11 台因网络不可达未验证。

已合并上游改动并把 main 推送到 GitHub（979ccd5）与标签 v2.1.2；GitHub Release 的资产上传仍未完成，见下节。

## v2.1.2 合并发布说明

发布到 GitHub 时发现远端 main 已先发布了一个内容不同的 v2.1.1（提交 5f98885「map Sub-Store targets to official producer names」，16:54，改 VERSION/sb.sh/install.sh/lib/sub-report.sh/tests/smoke.sh/README/index.html）。为不产生两个内容不同的同版本号发布物，本次把该改动与本地审计升级合并后发布为 **v2.1.2**。

- 合并内容：采用上游的 `substore_official_target`（官方生产器名区分大小写，`SingBox`→`sing-box`、`ClashMeta`→`mihomo`，`auto` 省略 `?target=`），并保留本地重写的诊断、锁、迁移与私有暂存逻辑。
- 新发布包 SHA-256：`27572dd38695d9f8548fcc79c0666b64d24eee20353bae359baf21d8caa90b77`（`singbox-manager-v2.1.2.tar.gz`，tar 1.35 / gzip 1.13，WSL 原生目录构建，两次构建同哈希）；引导安装器 SHA-256 随 pin 更新。
- 合并后回归：smoke 413 通过 / 0 失败，subscription 32 通过 / 0 失败（新增目标归一与 `auto` 省略 target 用例），config 18 组、runtime 46、delete 45 全部通过；发布门禁 `scripts/check-version.sh` 通过。
- 线上影响：已升级到 2.1.1 的 18 台机器仍运行上一版本，Sub-Store 目标名未归一（`?target=SingBox` 对官方后端可能不被接受）；如需该修复需再升级到 2.1.2。
