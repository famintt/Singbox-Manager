#!/usr/bin/env bash
# openrc 模板内的 PID_FILE 为模板变量（定义于 sb.sh），按要求豁免 SC2153。
# shellcheck disable=SC2153
set -eEuo pipefail

umask 077

read_restart_count() {
  local tag="$1"
  local file="${RUNTIME_DIR}/${tag}.restart_count"
  [ -f "${file}" ] || {
    printf '0'
    return 0
  }
  tr -dc '0-9' <"${file}" 2>/dev/null | grep -E '^[0-9]+$' || printf '0'
}

bump_restart_count() {
  local tag="$1"
  local file="${RUNTIME_DIR}/${tag}.restart_count"
  local current
  current="$(read_restart_count "$tag")"
  printf '%s' "$((current + 1))" >"${file}.tmp" && chmod 600 "${file}.tmp" && mv "${file}.tmp" "${file}"
}

reset_restart_count() {
  local tag="$1"
  rm -f "${RUNTIME_DIR}/${tag}.restart_count"
}

write_pid_file() {
  local pid_file="$1"
  local pid="$2"
  printf '%s\n' "$pid" >"$pid_file"
  chmod 600 "$pid_file"
}

read_pid_file() {
  local pid_file="$1"
  local content
  [ -f "$pid_file" ] || return 1
  content="$(tr -d ' \r\n' <"$pid_file")"
  # PID 文件只接受纯数字，拒绝负数、特殊值与被污染的内容
  [[ "${content}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${content}"
}

pid_matches_binary() {
  local pid="$1"
  local binary="$2"
  [ -n "${pid}" ] && [ -n "${binary}" ] || return 1
  local exe="" arg
  local -a argv=()
  exe="$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)"
  [ -n "${exe}" ] || return 1
  if [ "${exe}" = "${binary}" ] || [ "${exe}" = "${binary} (deleted)" ]; then
    return 0
  fi
  # Alpine gcompat 等 ELF 解释器场景：内核记录的 /proc/PID/exe 是加载器
  # （ld-linux*/ld-musl*），真实程序路径只在 argv 里。只在 exe 确为加载器、
  # 且 argv 中精确出现预期二进制时才认，避免把无关进程当成本实例。
  case "${exe##*/}" in
  ld-linux*.so* | ld-musl*.so*)
    mapfile -d '' -t argv <"/proc/${pid}/cmdline" 2>/dev/null || return 1
    for arg in "${argv[@]}"; do
      [ "${arg}" = "${binary}" ] && return 0
    done
    ;;
  esac
  return 1
}

pid_matches_binary_or_alive() {
  local pid="$1"
  local binary="$2"
  [ -n "${pid}" ] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  if [ ! -d /proc ]; then
    return 0
  fi
  pid_matches_binary "${pid}" "${binary}"
}

kill_pid_file() {
  local pid_file="$1"
  local expect="${2:-}"
  local pid
  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  rm -f "${pid_file}"
  [ -n "${pid}" ] || return 0

  # 提供预期二进制时先做身份校验（需 /proc，root 下可用）
  if [ -n "${expect}" ] && [ -d /proc ] && ! pid_matches_binary "${pid}" "${expect}"; then
    if kill -0 "${pid}" 2>/dev/null; then
      print_warn "PID ${pid} 已不属于 ${expect}（疑似 PID 复用），跳过终止。"
    fi
    return 0
  fi

  kill "${pid}" >/dev/null 2>&1 || return 0
  # TERM 后等待退出，最多 5 秒，仍存活则 KILL
  for _ in 1 2 3 4 5; do
    kill -0 "${pid}" 2>/dev/null || return 0
    sleep 1
  done
  kill -9 "${pid}" >/dev/null 2>&1 || true
  return 0
}

compute_go_mem_limit_mb() {
  local role="${1:-core}" total_kb total_mb reserve pool count=0 sidecars=0 sub_mb=0 core_mb argo_mb pct _tag protocol _port _mode cores=1
  total_kb="$(effective_memory_kb)" || return 1
  [[ "$total_kb" =~ ^[1-9][0-9]*$ ]] || return 1
  total_mb=$((total_kb / 1024))
  [ "$total_mb" -gt 0 ] || return 1
  # Reserve OS/native allocations first; divide the remaining Go budget across all tunnels.
  # Scale the native reserve with the host: a flat 32MiB reserve eats a quarter of
  # a 128MiB box before any tunnel is budgeted.
  reserve=$((total_mb / 4)); [ "$reserve" -ge 24 ] || reserve=24
  [ "$reserve" -le $((total_mb / 3)) ] || reserve=$((total_mb / 3))
  if [ -f "${NODES_FILE:-}" ]; then
    local inventory
    inventory="$(node_meta_bulk)" || return 1
    while IFS=$'\t' read -r _tag protocol _port _mode; do
      case "$protocol" in vless-argo) count=$((count + 1)) ;; esac
    done <<<"$inventory"
  fi
  if declare -F sub_enabled >/dev/null && sub_enabled; then
    sub_mb=8
    if [ "$(sub_mode)" = temp ]; then count=$((count + 1)); fi
  fi
  resource_other_manager_counts || return 1
  cores=$((1 + RESOURCE_OTHER_CORE_COUNT))
  count=$((count + RESOURCE_OTHER_ARGO_COUNT)); sidecars=$((sidecars + RESOURCE_OTHER_AUX_COUNT))
  sub_mb=$((sub_mb + RESOURCE_OTHER_SUB_MB))
  local sidecar_mb=16
  [ "$total_mb" -ge 256 ] || sidecar_mb=8
  pool=$((total_mb - reserve - sub_mb - sidecars * sidecar_mb))
  [ "$pool" -ge 24 ] || { print_err "系统及侧车预留后内存不足。"; return 1; }
  pct="${SBM_GOMEM_LIMIT_PCT:-60}"
  [[ "$pct" =~ ^[1-9][0-9]?$ ]] && [ "$pct" -le 85 ] || return 1
  # A single process must also leave headroom below the remaining native/RSS
  # allowance. Splitting Argo and core budgets never spends the reserved share.
  pool=$((pool * 85 / 100))
  if [ "$count" -gt 0 ]; then core_mb=$((pool * pct / 100 / cores)); argo_mb=$(((pool - core_mb * cores) / count))
  else core_mb=$((pool / cores)); argo_mb=0; fi
  # Hard floors keep a single Go process from thrashing; the advisory band
  # (below 24/16) is a warning, not a refusal, so small hosts can still run one
  # core plus one Argo tunnel alongside another manager.
  if [ "$core_mb" -lt 16 ] || { [ "$count" -gt 0 ] && [ "$argo_mb" -lt 10 ]; }; then
    print_err "内存预算不足：${total_mb}MiB，核心 ${core_mb}MiB / Argo ${argo_mb}MiB（含同机其它管理器占用）；请减少节点。"; return 1
  fi
  if [ "$core_mb" -lt 24 ] || { [ "$count" -gt 0 ] && [ "$argo_mb" -lt 16 ]; }; then
    print_warn "内存偏紧：核心 GOMEMLIMIT=${core_mb}MiB、Argo=${argo_mb}MiB；同机共存时转发可能变慢。"
  fi
  case "$role" in core) printf '%s' "$core_mb" ;; argo) [ "$argo_mb" -gt 0 ] || argo_mb=16; printf '%s' "$argo_mb" ;; *) return 1 ;; esac
}

go_mem_limit_value() {
  local mb
  mb="$(compute_go_mem_limit_mb "${1:-core}")" || return 1
  [ -n "${mb}" ] || return 1
  printf '%sMiB' "${mb}"
}

systemd_available() {
  command_exists systemctl && [ -d /run/systemd/system ]
}

openrc_available() {
  command_exists rc-service && [ -x /sbin/openrc-run ]
}

systemd_timer_active() {
  local line
  line="$(systemctl list-timers --all --no-legend "${WATCHDOG_TIMER_NAME}" 2>/dev/null | head -n 1 || true)"
  [ -n "${line}" ] || return 1
  [[ "${line}" == n/a* ]] && return 1
  return 0
}

# Administrative state remains root-only; only the rendered config/certs are group-readable.
ensure_service_identity() {
  local row uid gid shell
  if ! id "${SERVICE_USER:-singbox-manager}" >/dev/null 2>&1; then
    if command_exists useradd; then
      useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin singbox-manager || return 1
    elif command_exists adduser && command_exists addgroup; then
      addgroup -S singbox-manager >/dev/null 2>&1 || true
      adduser -S -D -H -h /nonexistent -s /sbin/nologin -G singbox-manager singbox-manager || return 1
    else print_err "无法创建 singbox-manager 专用服务账户。"; return 1; fi
  fi
  row="$(awk -F: '$1=="singbox-manager" {print $3 ":" $4 ":" $7}' /etc/passwd)" || return 1
  IFS=: read -r uid gid shell <<<"$row"
  [[ "$uid" =~ ^[1-9][0-9]*$ ]] && [[ "$gid" =~ ^[1-9][0-9]*$ ]] || return 1
  case "$shell" in */nologin|*/false) ;; *) print_err "同名账户允许交互登录，拒绝复用。"; return 1 ;; esac
  [ "$(id -g singbox-manager)" = "$gid" ] || return 1
}

service_ensure_parent_traversal() {
  local dir parent mode
  [ -n "${BASE_DIR:-}" ] || return 1
  dir="${BASE_DIR}"
  while :; do
    parent="$(dirname "${dir}")"
    [ "${parent}" != "${dir}" ] || break
    dir="${parent}"
    [ "${dir}" != "/" ] || break
    [ -d "${dir}" ] || { print_err "父目录不存在：${dir}"; return 1; }
    mode="$(stat -c '%a' "${dir}" 2>/dev/null)" || { print_err "无法读取目录权限：${dir}"; return 1; }
    case "${mode: -1}" in
    1 | 3 | 5 | 7) continue ;;
    esac
    print_warn "父目录 ${dir} 权限 ${mode} 阻止服务用户穿越，已改为 $(printf '%o' "$((8#${mode} | 1))")。"
    chmod o+x "${dir}" || { print_err "无法为服务用户放开父目录穿越：${dir}"; return 1; }
  done
}

prepare_service_permissions() {
  [ "${SBM_TEST_MODE:-0}" != 1 ] || return 0
  ensure_service_identity || return 1
  service_ensure_parent_traversal || return 1
  local path
  for path in "$BASE_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "$CONFIG_FILE"; do
    [ ! -L "$path" ] || { print_err "服务路径不可为符号链接：$path"; return 1; }
  done
  chown root:singbox-manager "$BASE_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "$CONFIG_FILE" || return 1
  chmod 0710 "$BASE_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" || return 1
  chmod 0640 "$CONFIG_FILE" || return 1
  while IFS= read -r -d '' path; do
    [ ! -L "$path" ] && chown root:singbox-manager "$path" && chmod 0640 "$path" || return 1
  done < <(find "$CERT_DIR" -maxdepth 1 -type f \( -name '*.key' -o -name '*.crt' \) -print0)
  install -d -m 0700 -o singbox-manager -g singbox-manager "$RUNTIME_DIR/core" || return 1
  path="$LOG_DIR/sing-box.log"
  [ ! -L "$path" ] || return 1
  [ -e "$path" ] || : >"$path"
  chown singbox-manager:singbox-manager "$path" && chmod 0600 "$path"
}

# 启动前的 `sing-box check` 超时（秒）：慢机/高负载下历史硬编码 30s 会让
# systemd ExecStartPre / OpenRC start_pre 把仍在正常校验的进程杀掉，
# 表现为服务永远起不来（start-limit 或启动即 failed）。默认 60，可用
# SBM_CHECK_TIMEOUT 单独覆盖，或跟随 SBM_RUNTIME_TIMEOUT。
service_check_timeout() {
  local t="${SBM_CHECK_TIMEOUT:-${SBM_RUNTIME_TIMEOUT:-60}}"
  [[ "$t" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$t" -le 600 ] || t=60
  printf '%s' "$t"
}

create_systemd_units() {
  prepare_service_permissions || return 1
  local mem_line=""
  local mem_limit gc_value gogc_line memory_high_line memory_max_line nofile_line
  local mem_high mem_max
  mem_limit="$(go_mem_limit_value core)" || return 1
  if [ -n "${mem_limit}" ]; then
    mem_line="Environment=GOMEMLIMIT=${mem_limit}"
  fi
  gc_value="$(resource_go_gc_value)" || return 1
  gogc_line="Environment=GOGC=$gc_value"
  mem_high="$(manager_env_or_setting "mem_high_mb")"
  mem_max="$(manager_env_or_setting "mem_max_mb")"
  memory_high_line=""
  memory_max_line=""
  if [ -n "${mem_high}" ] && [[ "${mem_high}" =~ ^[0-9]+$ ]] && [ "${mem_high}" -gt 0 ]; then
    memory_high_line="MemoryHigh=${mem_high}M"
  fi
  if [ -n "${mem_max}" ] && [[ "${mem_max}" =~ ^[0-9]+$ ]] && [ "${mem_max}" -gt 0 ]; then
    memory_max_line="MemoryMax=${mem_max}M"
  fi
  # P2：放宽文件描述符上限，适配高连接数
  nofile_line="LimitNOFILE=1048576"
  local check_timeout
  check_timeout="$(service_check_timeout)"

  cat >"${SYSTEMD_SERVICE_FILE}" <<EOF
[Unit]
Description=Singbox Manager
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=singbox-manager
Group=singbox-manager
WorkingDirectory=${BASE_DIR}
ExecStartPre=/usr/bin/timeout -k 2 ${check_timeout} ${SINGBOX_BIN} check -c ${CONFIG_FILE}
${mem_line}
${gogc_line}
${memory_high_line}
${memory_max_line}
${nofile_line}
ExecStart=${SINGBOX_BIN} run -c ${CONFIG_FILE}
Restart=on-failure
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProcSubset=pid
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
# 5.1：纵深加固——系统调用白名单裁剪 + EPERM 静默 + 能力边界只留网络授权；
#   地址族收窄（AF_NETLINK 为 auto_detect_interface 路由探测所需保留）
SystemCallFilter=@system-service
SystemCallFilter=~@chown
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM
# SEC-03：只需要绑定特权端口；CAP_NET_RAW 对代理进程非必需，收窄以降低被利用面。
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
OOMPolicy=kill
OOMScoreAdjust=-100
RestartSteps=10
RestartSec=3
MemorySwapMax=0
# SEC-03：ProtectSystem=strict 下只有显式列出的路径可写。旧值 ReadWritePaths=${BASE_DIR}
# 让节点/密钥/证书整个数据目录都可写；运行期其实只需要日志与 runtime。
# ReadOnlyPaths 显式声明配置与证书仍需可读（strict 已只读，这里固定语义，避免以后放宽）。
ReadOnlyPaths=${CONFIG_FILE} ${CERT_DIR}
ReadWritePaths=${LOG_DIR}/sing-box.log ${RUNTIME_DIR}/core

[Install]
WantedBy=multi-user.target
EOF

  cat >"${SYSTEMD_WATCHDOG_SERVICE_FILE}" <<EOF
[Unit]
Description=Singbox Manager Watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${WATCHDOG_TARGET}
KillMode=process
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectProc=invisible
ProcSubset=pid
ReadWritePaths=${BASE_DIR} ${LIB_DIR}
EOF

  cat >"${SYSTEMD_WATCHDOG_TIMER_FILE}" <<EOF
[Unit]
Description=Run Singbox Manager Watchdog Every Minute

# C1：开机首检 90s→30s（端口探活并行后单轮足够快，提前拉起可缩短故障窗口）
[Timer]
OnBootSec=30
OnUnitActiveSec=60
Unit=${WATCHDOG_SERVICE_NAME}.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || return 1
  systemctl enable "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 || return 1
}

# util-linux setpriv 支持服务启动所需的全部参数；BusyBox setpriv 同名存在但
# 不识别 --reuid/--inh-caps/--ambient-caps，必须实际执行一次才能判定。
# 探针保持与真实启动一致的 6 个选项，后接 true（测试 stub 依赖该参数个数）。
setpriv_usable_path() {
  local setpriv_path
  command_exists setpriv || return 1
  setpriv_path="$(command -v setpriv 2>/dev/null)" || return 1
  "${setpriv_path}" --reuid=0 --regid=0 --init-groups \
    --inh-caps=+net_bind_service --ambient-caps=+net_bind_service \
    --no-new-privs true >/dev/null 2>&1 || return 1
  printf '%s\n' "${setpriv_path}"
}

setpriv_supports_service_flags() {
  setpriv_usable_path >/dev/null
}

create_openrc_units() {
  prepare_service_permissions || return 1
  local setpriv_path mem_line gogc_line check_timeout
  local mem_limit gc_value
  setpriv_path="$(setpriv_usable_path)" || {
    print_err "OpenRC 专用用户启动需要 util-linux setpriv（当前 setpriv 不支持所需选项）。"
    return 1
  }
  mem_line=""
  gogc_line=""
  mem_limit="$(go_mem_limit_value core)" || return 1
  if [ -n "${mem_limit}" ]; then
    mem_line="export GOMEMLIMIT=${mem_limit}"
  fi
  gc_value="$(resource_go_gc_value)" || return 1
  gogc_line="export GOGC=$gc_value"
  check_timeout="$(service_check_timeout)"

  cat >"${OPENRC_SERVICE_FILE}" <<EOF
#!/sbin/openrc-run

name="${SERVICE_NAME}"
description="Singbox Manager"
command="${setpriv_path}"
command_args="--reuid=singbox-manager --regid=singbox-manager --init-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service --no-new-privs ${SINGBOX_BIN} run -c ${CONFIG_FILE}"
command_background=true
pidfile="${PID_FILE}"

depend() {
  need net
}

start_pre() {
  mkdir -p ${BASE_DIR}/logs ${RUNTIME_DIR}
  timeout -k 2 ${check_timeout} ${SINGBOX_BIN} check -c ${CONFIG_FILE} >/dev/null
  ${mem_line}
  ${gogc_line}
}
EOF

  chmod 0755 "${OPENRC_SERVICE_FILE}"
  rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || true

  if command_exists rc-service && [ -x /etc/init.d/crond ]; then
    rc-update add crond default >/dev/null 2>&1 || true
    rc-service crond start >/dev/null 2>&1 || true
  fi
}

create_cron_watchdog() {
  if ! command_exists crontab; then
    print_warn "未找到 crontab，已跳过 watchdog 的 cron 创建。"
    return 0
  fi

  (
    crontab -l 2>/dev/null | grep -Fv "${WATCHDOG_TARGET}" | grep -Fv "no crontab for" || true
    echo "* * * * * ${WATCHDOG_TARGET} >/dev/null 2>&1"
  ) | crontab -
}

service_state() {
  local state rc
  if systemd_available; then
    state="$(systemctl show -p ActiveState --value "${SERVICE_NAME}" 2>/dev/null)" || { printf '未知（查询失败）'; return 0; }
    case "$state" in
      active|reloading) printf '运行中' ;;
      inactive) printf '已停止' ;;
      failed) printf '失败' ;;
      activating|deactivating) printf '切换中' ;;
      *) printf '未知（%s）' "${state:-无状态}" ;;
    esac
    return 0
  fi

  if openrc_available; then
    if rc-service "${SERVICE_NAME}" status >/dev/null 2>&1; then
      printf '运行中'
    else
      rc=$?
      case "$rc" in 3) printf '已停止' ;; *) printf '未知（查询失败:%s）' "$rc" ;; esac
    fi
    return 0
  fi

  local pid
  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  # 存活且确为 sing-box 实例才显示运行中，防止 PID 复用导致误报
  if [ -n "${pid}" ] && pid_matches_binary_or_alive "${pid}" "${SINGBOX_BIN}"; then
    printf '运行中'
  else
    printf '已停止'
  fi
}

service_is_running() {
  local pid
  if systemd_available; then
    systemctl is-active --quiet "${SERVICE_NAME}"
  elif openrc_available; then
    rc-service "${SERVICE_NAME}" status >/dev/null 2>&1
  else
    pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
    [ -n "$pid" ] && pid_matches_binary_or_alive "$pid" "${SINGBOX_BIN}"
  fi
}

argo_node_is_running() {
  local pid
  pid="$(read_pid_file "${RUNTIME_DIR}/$1.pid" 2>/dev/null || true)"
  [ -n "$pid" ] && pid_matches_binary_or_alive "$pid" "${CLOUDFLARED_BIN}"
}

capture_service_runtime_state() {
  local dir="$1" tag protocol port _mode metadata
  mkdir -p "$dir" || return 1
  if service_is_running; then printf '1\n'; else printf '0\n'; fi >"$dir/service-active" || return 1
  : >"$dir/argo-active-tags" || return 1
  metadata="$(node_meta_bulk)" || return 1
  while IFS=$'\t' read -r tag protocol port _mode; do
    case "$protocol" in
      vless-argo) if argo_node_is_running "$tag"; then printf '%s\n' "$tag" >>"$dir/argo-active-tags" || return 1; fi ;;
    esac
  done <<<"$metadata"
  chmod 600 "$dir/service-active" "$dir/argo-active-tags"
}

restore_service_runtime_state() {
  local dir="$1" active tag protocol port _mode rc=0
  # Restore the saved policy rather than applying the failed invocation's overrides.
  # shellcheck disable=SC2034
  local socks5_wl_flag="" socks5_ips=""
  [ -r "$dir/service-active" ] && [ -f "$dir/argo-active-tags" ] || return 1
  IFS= read -r active <"$dir/service-active" || return 1
  case "$active" in 0|1) ;; *) return 1 ;; esac
  # Restore the exact active set, including tunnels intentionally stopped before the operation.
  while IFS=$'\t' read -r tag protocol port _mode; do
    [ "$protocol" = vless-argo ] || continue
    if ! grep -Fxq -- "$tag" "$dir/argo-active-tags"; then stop_argo_node "$tag" || rc=1; fi
  done < <(node_meta_bulk)
  if [ "$active" = 1 ]; then start_service || rc=1; else stop_service || rc=1; fi
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [[ "$tag" =~ ^[a-zA-Z0-9_-]+$ ]] || { rc=1; continue; }
    if ! argo_node_is_running "$tag"; then start_argo_node "$tag" || rc=1; fi
  done <"$dir/argo-active-tags"
  # Legacy protocol sidecars are retired separately; saved active tags never restart them.
  return "$rc"
}

# SEC-04：白名单开关的唯一判定入口（安装期放行、启动期应用、watchdog 补白名单共用）。
socks5_whitelist_enabled() {
  case "$(manager_env_or_setting "socks5_wl_flag" "")" in
  true | 1 | yes | on) return 0 ;;
  esac
  return 1
}

# Keep the installed guard while services stop/restart; replace it only after a new chain is complete.
socks5_whitelist_cleanup() {
  local keep="${1:-}" ipt nums n chain
  for ipt in iptables ip6tables; do
    command_exists "$ipt" || continue
    nums="$("$ipt" -L INPUT --line-numbers -n 2>/dev/null | awk -v k="$keep" '$2 ~ /^SBM_SOCKS5_WL/ && $2 != k {print $1}' | sort -rn)" || return 1
    for n in $nums; do "$ipt" -D INPUT "$n" >/dev/null 2>&1 || return 1; done
    while IFS= read -r chain; do
      [ -n "$chain" ] && [ "$chain" != "$keep" ] || continue
      "$ipt" -F "$chain" >/dev/null 2>&1 || return 1
      "$ipt" -X "$chain" >/dev/null 2>&1 || return 1
    done < <("$ipt" -S 2>/dev/null | awk '$1 == "-N" && $2 ~ /^SBM_SOCKS5_WL/ {print $2}')
  done
}

socks5_whitelist_apply() {
  local ips ip ipt family port tag protocol _mode transport
  local chain="SBM_SOCKS5_WL_${BASHPID}_${RANDOM}"
  local -a tables=(iptables)
  if ! socks5_whitelist_enabled; then
    socks5_whitelist_cleanup || print_warn "未启用白名单；清理旧规则失败，请检查防火墙权限。"
    return 0
  fi
  command_exists iptables || { print_err "白名单已启用但缺少 iptables，拒绝启动。"; return 1; }
  if [ -e /proc/net/if_inet6 ]; then
    command_exists ip6tables || { print_err "IPv6 已启用但缺少 ip6tables，拒绝启动。"; return 1; }
    tables+=(ip6tables)
  fi
  ips="$(manager_env_or_setting socks5_ips "")"
  [ -n "$ips" ] || { print_err "白名单已启用但 socks5_ips 为空，拒绝启动。"; return 1; }
  for ip in ${ips//,/ }; do
    is_valid_ip_or_cidr "$ip" || { print_err "白名单包含非法 IP/CIDR：$ip"; return 1; }
  done
  for ipt in "${tables[@]}"; do
    "$ipt" -N "$chain" >/dev/null 2>&1 || return 1
    # Local health checks must remain possible without exposing a remote source.
    "$ipt" -A "$chain" -i lo -j ACCEPT >/dev/null 2>&1 || return 1
    for ip in ${ips//,/ }; do
      case "$ip" in *:*) family=6 ;; *) family=4 ;; esac
      case "$ipt:$family" in iptables:6|ip6tables:4) continue ;; esac
      "$ipt" -A "$chain" -s "$ip" -j ACCEPT >/dev/null 2>&1 || return 1
    done
    "$ipt" -A "$chain" -j DROP >/dev/null 2>&1 || return 1
  done
  while IFS=$'\t' read -r tag protocol port _mode; do
    [ "$protocol" = socks5 ] || continue
    [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    for ipt in "${tables[@]}"; do
      for transport in tcp udp; do
        "$ipt" -I INPUT 1 -p "$transport" --dport "$port" -m comment --comment sbm_socks5_wl -j "$chain" >/dev/null 2>&1 || return 1
      done
    done
  done < <(node_meta_bulk)
  socks5_whitelist_cleanup "$chain"
}

stop_service() {
  local log_file="${BASE_DIR}/logs/sing-box.log" reason_file="${BASE_DIR}/logs/stop_reason.log" prev_file="${BASE_DIR}/logs/stop_reason.prev.log"
  if [ -s "${log_file}" ]; then
    if [ -s "${reason_file}" ] && [ ! -L "${reason_file}" ]; then
      cp -p -- "${reason_file}" "${prev_file}" 2>/dev/null || true
      chmod 600 "${prev_file}" 2>/dev/null || true
    fi
    tail -n 50 "${log_file}" >"${reason_file}" 2>/dev/null || true
    chmod 600 "${reason_file}" 2>/dev/null || true
  fi
  if systemd_available; then
    if ! systemctl stop "${SERVICE_NAME}" >/dev/null 2>&1; then
      # 不用失败的 is-active 查询当作“已停止”的证据：查询本身报错同样非零。
      print_err "停止 ${SERVICE_NAME} 失败（systemctl stop 返回非零）。"
      return 1
    fi
  elif openrc_available; then
    rc-service "${SERVICE_NAME}" stop >/dev/null 2>&1 || true
    kill_pid_file "${PID_FILE}" "${SINGBOX_BIN}"
  else
    kill_pid_file "${PID_FILE}" "${SINGBOX_BIN}" || return 1
  fi

  if service_is_running; then
    print_err "服务仍在运行，停止失败。"
    return 1
  fi
  return 0
}

ensure_low_memory_guard() {
  local total_kb avail_mb low_mb
  low_mb="${SBM_LOW_MEM_MB:-200}"
  total_kb="$(effective_memory_kb)"
  [ -n "${total_kb}" ] || return 0
  avail_mb=$((total_kb / 1024))
  if [ "${avail_mb}" -lt "${low_mb}" ]; then
    print_warn "检测到低内存环境（约 ${avail_mb}MB < ${low_mb}MB）：为 sing-box/cloudflared 分配共享 GOMEMLIMIT 预算，启用更积极的 GC，并使用 cloudflared http2 模式。"
    print_warn "GOMEMLIMIT 是 Go 内存软目标；建议减少协议节点与同时运行的 Argo 隧道，预留系统及网络缓冲空间。"
  fi
}

# P1：返回正在运行的 sing-box 实例 PID（systemd 取 MainPID，其余读 PID_FILE），
# 未运行或 PID 非法时返回 1。不做二进制身份校验，交由调用方决定是否可信。
running_singbox_pid() {
  local pid
  if systemd_available; then
    pid="$(systemctl show -p MainPID --value "${SERVICE_NAME}" 2>/dev/null || true)"
    [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s' "${pid}"
    return 0
  fi
  pid="$(read_pid_file "${PID_FILE}" 2>/dev/null || true)"
  [ -n "${pid}" ] || return 1
  printf '%s' "${pid}"
  return 0
}

# P1：配置重载。sing-box 官方不支持 SIGHUP 热重载（Issue #284，2022-12 至今未实现），
# 仅注册 SIGINT/SIGTERM；未忽略的 SIGHUP 默认直接终止进程，nohup 启动时又会被置为
# SIG_IGN 而静默无效。因此统一为"校验通过 → stop + start（systemd 即 restart，秒级）"：
#   - 配置校验失败 → fail-closed，拒绝重载并返回 1（保留运行中的旧配置）；
#   - 服务未运行 → 直接完整启动。
#   就绪自检（P3）在非测试环境于重启后执行，端口未监听时给出明确报错。
reload_service() {
  if ! run_bounded "${SINGBOX_BIN}" check -c "${CONFIG_FILE}" >/dev/null 2>&1; then
    print_err "配置校验失败，已拒绝重载（保留现有运行配置）。"
    return 1
  fi
  stop_service || return 1
  start_service || return 1
  return 0
}

# P3：等待一组 TCP 端口可探活（就绪自检核心）。
#   重试次数默认 60（SBM_READINESS_RETRIES），间隔默认 1s（SBM_READINESS_INTERVAL）；
#   每次探活 1s 超时。UDP 节点不在此列（见 verify_data_plane_ready）。
#   慢机（低配 VPS/高负载）sing-box 从 exec 到监听可能 18-20s 甚至更久，
#   固定 3 次（约 6s）或 20 次都会在就绪前误判并回滚；60 次提供足够窗口，
#   最后一轮失败后不再空 sleep。
await_tcp_ports() {
  local host="$1" ports="$2" tries="${3:-${SBM_READINESS_RETRIES:-60}}"
  local interval="${SBM_READINESS_INTERVAL:-1}"
  local attempt port all_ok job idx end
  local -a port_list=() jobs=()
  [ -n "${ports}" ] || return 0
  [[ "${tries}" =~ ^[1-9][0-9]*$ ]] || tries=60
  [[ "${interval}" =~ ^[0-9]+([.][0-9]+)?$ ]] || interval=1
  for port in ${ports}; do
    [[ "${port}" =~ ^[0-9]+$ ]] && port_list+=("${port}")
  done
  [ "${#port_list[@]}" -gt 0 ] || return 0
  for ((attempt = 1; attempt <= tries; attempt++)); do
    all_ok=1
    if [ "${#port_list[@]}" -gt 1 ]; then
      # 分批并行（每批 16 个）：端口多时旧实现退化为逐个串行，
      # 一次 attempt 就能吃掉 N 秒，远超则就绪窗口。
      idx=0
      while [ "${idx}" -lt "${#port_list[@]}" ]; do
        end=$((idx + 16))
        [ "${end}" -le "${#port_list[@]}" ] || end="${#port_list[@]}"
        jobs=()
        for ((; idx < end; idx++)); do
          (probe_tcp_port "${host}" "${port_list[idx]}" 1 >/dev/null 2>&1) &
          jobs+=("$!")
        done
        for job in "${jobs[@]}"; do
          if ! wait "${job}" 2>/dev/null; then
            all_ok=0
          fi
        done
        [ "${all_ok}" = 1 ] || break
      done
    else
      probe_tcp_port "${host}" "${port_list[0]}" 1 || all_ok=0
    fi
    [ "${all_ok}" = 1 ] && return 0
    # Last attempt: return straight to caller instead of an extra sleep.
    if [ "${attempt}" -lt "${tries}" ]; then
      sleep "${interval}"
    fi
  done
  return 1
}

# P3：数据面就绪自检——render/start/reload 后逐个探活 TCP 类入站端口，
# 未监听时明确报出端口（端口冲突/绑定失败定位）；纯 UDP（hy2/tuic）节点
# 与全 UDP 部署跳过（TCP 探活不适用，进程存活由 watchdog 保证）。
verify_data_plane_ready() {
  # 全节点仅需 protocol/port 两字段：用 node_meta_bulk 一次 jq 拿到（9.3 jq 批量化）
  # 字段顺序同 node_value：protocol / port；node_meta_bulk 输出 4 列，argo_mode 用占位列吸收（F-09）
  local tag protocol port _argo ports="" tcp_count=0 inventory
  [ -f "${NODES_FILE}" ] || return 0
  inventory="$(node_meta_bulk)" || return 1
  while IFS=$'\t' read -r tag protocol port _argo; do
    [ -n "${tag}" ] || continue
    tcp_probeable_protocol "$protocol" || continue
    [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
    ports="${ports} ${port}"
    tcp_count=$((tcp_count + 1))
  done <<<"$inventory"
  if [ "${tcp_count}" -eq 0 ]; then
    print_info "当前无 TCP 类入站节点（均为 UDP 或空），跳过端口就绪探活。"
    return 0
  fi
  ports="${ports# }"
  if await_tcp_ports "127.0.0.1" "${ports}"; then
    print_ok "数据面就绪：${tcp_count} 个 TCP 入站端口可探测。"
    return 0
  fi
  print_err "数据面就绪自检失败：TCP 入站端口未监听或存在冲突。端口：${ports}"
  print_err "可用 ss -ltnup 检查占用情况；确认冲突后调整节点端口并重新应用。"
  return 1
}

start_service() {
  [ -x "${SINGBOX_BIN}" ] || { print_err "尚未安装 sing-box。"; return 1; }
  rotate_log_file "${BASE_DIR}/logs/sing-box.log" || true
  prepare_service_permissions || return 1
  run_bounded "${SINGBOX_BIN}" check -c "${CONFIG_FILE}" >/dev/null || return 1
  warn_if_bindv6only
  # Stop before installing a new guard; failed firewall setup must never leave a listener exposed.
  stop_service || return 1
  socks5_whitelist_apply || { print_err "SOCKS5 白名单应用失败，服务保持停止。"; return 1; }
  local mem_limit gc_value attempt wait_tries wait_interval setpriv_path
  mem_limit="$(go_mem_limit_value core)" || return 1
  gc_value="$(resource_go_gc_value)" || return 1
  if systemd_available; then
    if [ "${SBM_TEST_MODE:-0}" != 1 ]; then create_systemd_units || return 1; fi
    systemctl daemon-reload || return 1
    if ! systemctl restart "${SERVICE_NAME}" >/dev/null 2>&1 && ! systemctl start "${SERVICE_NAME}" >/dev/null 2>&1; then
      print_err "systemd 启动 sing-box 失败。"
      if systemctl is-failed --quiet "${SERVICE_NAME}" 2>/dev/null; then
        print_info "提示：如因重启次数上限触发 start-limit，可先执行 systemctl reset-failed ${SERVICE_NAME} 再重试。"
      fi
      stop_service || true
      return 1
    fi
    systemctl enable --now "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 || true
  elif openrc_available; then
    if [ "${SBM_TEST_MODE:-0}" != 1 ]; then create_openrc_units || return 1; fi
    if ! rc-service "${SERVICE_NAME}" restart >/dev/null 2>&1 && ! rc-service "${SERVICE_NAME}" start >/dev/null 2>&1; then
      print_err "OpenRC 启动 sing-box 失败。"
      stop_service || true
      return 1
    fi
  else
    local -a env_prefix=()
    [ -z "$mem_limit" ] || env_prefix+=(GOMEMLIMIT="$mem_limit")
    env_prefix+=(GOGC="$gc_value")
    setpriv_path="$(setpriv_usable_path)" || {
      print_err "专用账户启动需要 util-linux setpriv（当前 setpriv 不支持所需选项）。"
      return 1
    }
    (exec_without_manager_lock env "${env_prefix[@]}" "${setpriv_path}" --reuid=singbox-manager --regid=singbox-manager --init-groups \
      --inh-caps=+net_bind_service --ambient-caps=+net_bind_service --no-new-privs \
      "${SINGBOX_BIN}" run -c "${CONFIG_FILE}") >>"${BASE_DIR}/logs/sing-box.log" 2>&1 </dev/null &
    write_pid_file "${PID_FILE}" "$!" || return 1
  fi
  # 慢机（load 25-27）上 systemd Restart 退避/进程初始化可能要十几秒才稳定；
  # 历史只等 3 次×1s 就判"未保持运行"并 stop_service，形成启动失败死循环。
  wait_tries="${SBM_START_WAIT_RETRIES:-15}"
  [[ "${wait_tries}" =~ ^[1-9][0-9]*$ ]] || wait_tries=15
  wait_interval="${SBM_START_WAIT_INTERVAL:-1}"
  [[ "${wait_interval}" =~ ^[0-9]+([.][0-9]+)?$ ]] || wait_interval=1
  for ((attempt = 1; attempt <= wait_tries; attempt++)); do
    if service_is_running; then break; fi
    if [ "${attempt}" -lt "${wait_tries}" ]; then
      sleep "${wait_interval}"
    fi
  done
  if ! service_is_running; then
    print_err "sing-box 启动后未保持运行。"
    stop_service || true
    return 1
  fi
  if [ "${SBM_TEST_MODE:-0}" != 1 ] && ! verify_data_plane_ready; then
    stop_service || true
    return 1
  fi
  print_ok "服务状态：$(service_state)"

}

ensure_singbox_ready() {
  init_storage
  if [ ! -x "${SINGBOX_BIN}" ]; then
    print_info "检测到 sing-box 尚未安装，开始自动安装。"
    install_core
  fi
  # F-05：systemd unit 缺失时补建（历史上 install 若中途失败/被清理会留下无 unit 状态，
  # rep/restart/update 等后续流程单独 start 即失败；这里幂等重建，存在则覆盖为同内容）。
  if systemd_available && [ ! -f "${SYSTEMD_SERVICE_FILE}" ]; then
    print_info "systemd unit 缺失，重建服务单元。"
    create_systemd_units
  fi
  # F-06：OpenRC init 脚本缺失时同样补建。与 F-05 对称：当 sing-box/cloudflared
  # 已预置（如二进制旁路安装/install_core 未走）时，ensure_singbox_ready 不会触发
  # install_core，而 create_openrc_units 只在 install_core 里调用——缺失的
  # /etc/init.d/singbox-manager 会让 start_service 的 rc-service restart 报
  # "service does not exist" 令 rep/ins 整体回滚（Alpine/OpenRC 实测阻断）。
  if openrc_available && [ ! -f "${OPENRC_SERVICE_FILE}" ]; then
    print_info "OpenRC init 脚本缺失，重建服务单元。"
    create_openrc_units
    create_cron_watchdog
  fi
}
