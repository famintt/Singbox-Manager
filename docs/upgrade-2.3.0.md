# Singbox Manager 2.3.0 升级验收

日期：2026-12-05（Asia/Shanghai）。基线：ae81188 / 2.2.3。本文描述代码行为和本地隔离回归；真实主机两轮安装、协议 HTTP 传输及发布包结果由整体验收报告另行记录，不把函数替身视为实机数据。

## 审计要求与实现

| 编号 / 范围 | 实现和参考代码 | 本地验收 |
|---|---|---|
| SB-01 策略标签 | lib/install.sh 的 install_cloudflared_candidate，pin/latest/sha256 强制摘要 | 正确摘要安装；摘要错误先于候选执行失败 |
| SB-02 / SB2-01 / SB2-04 解析与信任 | cloudflared_resolve_target；非空白分隔符保留空字段，捕获失败，未知 channel 拒绝；TOFU 默认关闭，未知 latest 回退 pin | 关闭/未设置 TOFU、新版空摘要、错误 channel、已观察摘要漂移 |
| SB2-02 观察发布顺序 | lib/argo.sh 的 cloudflared_record_digest 显式检查读/写/chmod/mv，在缓存目录原子发布；安装器在二进制发布前保存观察 | 缓存写失败、缓存 rename 失败均保留旧缓存/二进制并清理临时文件 |
| SB2-03 执行预算 | lib/io.sh 的 run_bounded；核心 version/check 默认30秒，cloudflared version默认20秒，2秒终止宽限；无 timeout 失败关闭 | 1秒候选超时、非法预算、错误 version、旧二进制保留 |
| SB-03 下载预算 | download_file_multi 为所有镜像/工具/重试共享一个截止点；同目录临时下载后发布 | 双慢源、curl→wget、预算非法、下载失败保留旧文件 |
| SB-04 cgroup | lib/resources.sh 解析 /proc/self/cgroup、mountinfo、可见祖先、v1/v2、bind/namespace root；memory.high 仅压力信息 | 父/子更严、v1无限、未知/部分层次、bind root及命名空间夹具 |
| 内存与调优 | service.sh 的 compute_go_mem_limit_mb 与 tune.sh 使用有效内存；OS、订阅HTTP、Otter先预留，Go池在核心及全部Argo间分配 | 128/256/512MiB、多Argo及临时订阅隧道；不足组合失败 |
| SB-05 / CLI/UI | interface/index.html / build.py / worker.js；默认ins、计划预览、rep独立确认、秘密遮蔽、完整复制；env.sh响应NO_COLOR及非TTY | 前端自动回归16项；浏览器/360px/键盘人工验收待整体验收记录 |
| 更新续跑 | lib/install.sh 的 write_update_stage/read_update_stage/update_all，code_pending / code_committed_core_pending / core_pending | 代码失败重试原目标；已提交代码继续组件；恶意/无效回执拒绝；原29个KILL边界 |
| 卸载事务 | 外部 /run/lock 锁；捕获节点枚举；停止失败保留；删除前备份及阶段回执；recover.sh校验摘要和路径白名单 | 锁/枚举/停止/systemd禁用/daemon-reload/回执复制/删除故障、成功路径12组；生成入口在实占用锁下拒绝解包，并动态验证真实checksum/awk/tar与精确活动集合恢复；恢复材料保留 |
| 专用账户 | service.sh 的 prepare_service_permissions；专用非登录账户，root:group目录0710、配置/密钥0640、独立缓存0700；systemd与setpriv启动 | init/sanitize/reinit/subHTTP遍历权限、symlink拒绝；真实发行版行为以实机结果为准 |
| Otter隔离 | lib/otter.sh 及 argo.sh managed_proc_*；专属unit、精确exe/config/argv、PID出生身份、就绪等待、锁FD关闭 | 真实本地C进程、过期PID迁移、保留其他进程、foreign unit拒绝、原子unit发布 |
| 只读排障 | sb.sh doctor 不恢复未完成事务，cli_doctor 不初始化状态 | 空/损坏/待恢复目录内容、权限及mtime不变；待恢复明确返回非零 |
| 依赖预检 | auto_install在备份或核心变更前确认首次Argo依赖；失败释放锁；缺失/校验失败不触碰节点 | 下载失败早于核心及快照变更、已安装依赖不重复下载、无本机Argo/运行隧道时保留共享cloudflared |
| 机器名预检 | lib/sub.sh 的 sub_machine_preflight；ins/rep在init_storage前校验，订阅构建/上报先校验；ASCII大写转小写 | 6类非法输入在storage/build/identity前拒绝；合法大写在存储前规范化 |
| SB2-05 文件模式 | scripts/update-cloudflared-pin.sh Git可执行位100755 | git archive保留模式运行smoke，不对整棵源码chmod |

## 操作与恢复

升级默认使用可信固定版本或本机已有观察摘要。确需接受首次观察时，明确使用 CLOUDFLARED_ALLOW_TOFU=1；该选择不能替代独立可信摘要。

代码更新的 .update-stage 为0600数据文件，不执行其中内容。菜单会标记未完成阶段；update_all按回执续跑代码或组件。只有组件完整成功才删除回执，不把代码成功显示为整次更新成功。

卸载前生成 /var/backups/singbox-manager/uninstall-current，含文件包、SHA256、运行状态、watchdog cron及恢复脚本。恢复脚本在校验和解包前持有同一外部flock，恢复完成前保持互斥；未取得锁时不解包。归档白名单使用无斜杠字面正则歧义的路径字符串/单元名检查，并逐段拒绝父目录穿越。生成脚本必须实际执行到解包与运行恢复，仅通过bash -n不能证明嵌入awk有效。停止、依赖回执保存或删除失败返回非零并保留恢复材料；按提示执行 bash /var/backups/singbox-manager/uninstall-current/recover.sh。完成后先核验恢复包再移走备份；已完成的恢复包（stage=completed）会在下一次卸载前自动归档为 uninstall-prev-*，未完成（非 completed）的恢复包仍会阻止再次卸载。系统依赖包、共享mtp与cloudflared保留，避免影响同机其他管理器；恢复包不承诺恢复包管理器状态。

新显式sub_machine不接受空格、斜杠、控制字节或任意标点；节点显示名不受这一别名规则影响。旧已保存别名按原slug兼容，不自动重命名远端数据。默认稳定身份仍独立保存。

## 验证入口及边界

Linux原生文件系统干净检出运行 bash tests/run-upgrade-local.sh，再运行 smoke.sh、subscription-regressions.sh、delete-transactions.sh。原配置、订阅、删除、运行及更新事务回归与新夹具同时保留。测试使用合成凭据和后端，不执行未经校验的公网安装器。发布前另运行 scripts/check-version.sh，并重建bundle、安装器内嵌SHA及sidecar；代码提交号或版本号本身不等于资产一致性通过。

ShellCheck仍有既存SC2015等诊断，不能表述为全绿。资源预算是Go软上限，保留本地运行矩阵和RSS/PSI/OOM观测入口；本轮夹具不证明生产吞吐提高或固定百分比内存下降。多个Go进程的运行时和本地/native开销仍需实机测量。

sub_report_token/sub_read_token显式配置时分别读写；旧sub_token读写同权兼容回退仍保留并告警。服务端角色权限强制隔离属于独立Worker部署，本文不称其已强制迁移。共享Sub-Store全量写入仍需显式best-effort，存在后端无CAS时的多机并发冲突边界。

## 实机恢复缺陷补验

实机执行生成的recover.sh发现白名单awk的路径斜杠未转义，导致摘要校验成功后在解包前语法失败。已改为路径字符串与无路径分隔符的单元名正则，并增加实际执行生成脚本的五项用例：成功恢复、未知路径、父目录穿越、摘要损坏、运行恢复失败。成功用例执行真实tar检查/解包及实际restore_service_runtime_state，验证主服务与原Argo活动集合、恢复过程持锁和退出释放锁。故障用例不写入restored阶段。

卸载systemd分支使用显式.service单元名，主服务已经停止后单独disable；禁用或daemon-reload失败返回非零，保留安装与恢复包，并说明服务可能已停止、须执行恢复脚本。失败保留和随后恢复是两个操作，不声明自动回滚。故障注入必须匹配实际参数，不能把未触发的替身判为错误码被忽略。

## 实机权限竞态补验

host05 在重载时出现 core 读取托管证书 permission denied，随后 watchdog 恢复成功。该恢复不能抵消此前的启动失败。根因是 init_storage/sanitize_permissions 曾先把服务目录0710降为0700、配置/证书0640降为0600，再恢复专用组读取；watchdog 及 try_acquire_lock 在取得锁前也执行此过程，竞争者会越过主流程的互斥保护。

已改为专用账户存在时保持目录0710、配置和证书0640，nodes/secrets/settings仍为0600。锁成功之前只准备锁目录，不初始化安装状态；watchdog 在取得锁后才整理权限。新增逐个权限变更边界断言和真实降权UID/GID的并发文件读取：旧代码复现 PermissionError，修复代码连续维护期间保持配置和证书可读、管理数据不可读；争锁失败者不调用存储初始化。更新回滚夹具显式使用已安装lib目录0700，避免cp -a继承检出目录模式影响精确恢复预期。实机修复后二次安装/重载结论见整体验收，不用本地并发夹具替代真实主机结果。

systemd 关于 RestartSteps 缺少 RestartMaxDelaySec 的提示单独记录为现有非阻塞兼容性提示；本次权限修复不声称消除该提示。

## 续做阶段补充验收

恢复 eaf993c 的完整实现后，新增跨管理器资源计数：标准安装目录中其他管理器的非空节点状态也计入同一宿主预算，按各核心实际职责区分内置协议与独立侧车；Singbox 的 Snell/TUIC/Hysteria2 不误算成额外进程。每个管理器核心至少24MiB、每个Argo至少16MiB；不足时明确失败，不能让多套管理器各占一份整机容量。部分不可读的cgroup层次同样使用保守容量上限，pressure阈值继续与硬限制分开。新增合成多管理器状态回归检查协议归属、预算总和及测试隔离。

网页增加首次安装、追加、覆盖和只读排障任务入口，沿用原本秘密遮蔽、覆盖确认和真实复制。只读排障任务生成 sbm doctor，并明确显示其影响；sub_report_token也纳入秘密预览白名单。新任务入口通过实际页面脚本回归。
