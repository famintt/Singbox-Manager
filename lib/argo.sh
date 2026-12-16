#!/usr/bin/env bash
set -eEuo pipefail

umask 077

# Linux /proc birth time rejects stale PID records, including zombies. The comm
# field may contain spaces and parentheses, so remove it before counting fields.
managed_proc_birth() {
  local pid="$1" stat
  local -a fields
  [[ "${pid}" =~ ^[1-9][0-9]{0,9}$ ]] && [ "${pid}" -gt 1 ] || return 1
  IFS= read -r stat 2>/dev/null <"/proc/${pid}/stat" || return 1
  read -r -a fields <<<"${stat##*) }"
  case "${fields[0]:-}" in '' | Z | X | x) return 1 ;; esac
  [[ "${fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${fields[19]}"
}

managed_proc_exe() {
  local pid="$1" binary="$2" actual canonical
  actual="$(readlink "/proc/${pid}/exe" 2>/dev/null)" || return 1
  actual="${actual% (deleted)}"
  canonical="$(readlink -f -- "${binary}" 2>/dev/null)" || canonical="${binary}"
  [ "${actual}" = "${canonical}" ] || [ "${actual}" = "${binary}" ]
}

managed_proc_binary_name() {
  local pid="$1" actual
  actual="$(readlink "/proc/${pid}/exe" 2>/dev/null)" || return 1
  actual="${actual% (deleted)}"
  printf '%s' "${actual##*/}"
}

# Dynamically scoped output array. Preserve each NUL-separated argument.
managed_proc_argv() {
  local pid="$1" arg
  proc_argv=()
  while IFS= read -r -d '' arg; do proc_argv+=("${arg}"); done 2>/dev/null <"/proc/${pid}/cmdline"
  [ "${#proc_argv[@]}" -gt 0 ]
}

managed_proc_log() {
  local pid="$1" log="$2" output canonical
  output="$(readlink "/proc/${pid}/fd/1" 2>/dev/null)" || return 1
  canonical="$(readlink -f -- "${log}" 2>/dev/null)" || canonical="${log}"
  [ "${output% (deleted)}" = "${canonical}" ] || [[ "${output% (deleted)}" == "${canonical}".[0-9]* ]]
}

# Current records include the birth time. A v1.2.7 numeric-only record is
# accepted only if its binary and role-specific argv also match.
managed_pid_read() {
  local file="$1" verify="$2" pid recorded extra birth
  shift 2
  [ -f "${file}" ] && [ ! -L "${file}" ] || return 1
  read -r pid recorded extra <"${file}" || return 1
  [ -z "${extra}" ] || return 1
  birth="$(managed_proc_birth "${pid}")" || return 1
  [ -z "${recorded}" ] || [ "${recorded}" = "${birth}" ] || return 1
  "${verify}" "${pid}" "$@" && [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 1
  printf '%s %s\n' "${pid}" "${birth}"
}

managed_pid_stop() {
  local pid="$1" birth="$2" i
  [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
  kill -TERM "${pid}" 2>/dev/null || [ "$(managed_proc_birth "${pid}")" != "${birth}" ] || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
    sleep 0.1
  done
  kill -KILL "${pid}" 2>/dev/null || [ "$(managed_proc_birth "${pid}")" != "${birth}" ] || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 0
    sleep 0.1
  done
  return 1
}

managed_pid_stop_file() {
  local file="$1" pid birth identity
  if identity="$(managed_pid_read "$@")"; then
    read -r pid birth <<<"${identity}"
    managed_pid_stop "${pid}" "${birth}" || return 1
  fi
  rm -f -- "${file}"
}

# Launch without inheriting the manager flock or the caller's stdout pipe.
# Record the child as PID + birth before waiting for exec/readiness.
managed_spawn() {
  local file="$1" log="$2" pid birth tmp
  shift 2
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  (
    local_lock_fd="${LOCK_FD:-}"
    if [[ "${local_lock_fd}" =~ ^[0-9]+$ ]]; then exec {local_lock_fd}>&-; fi
    trap '' HUP
    exec "$@"
  ) </dev/null >>"${log}" 2>&1 &
  pid=$!
  if ! birth="$(managed_proc_birth "${pid}")"; then
    rm -f -- "${tmp}"
    return 1
  fi
  if ! printf '%s %s\n' "${pid}" "${birth}" >"${tmp}" || ! mv -fT -- "${tmp}" "${file}"; then
    managed_pid_stop "${pid}" "${birth}" || true
    rm -f -- "${tmp}"
    return 1
  fi
}

managed_wait_exec() {
  local file="$1" i pid birth
  read -r pid birth <"${file}" || return 1
  for ((i = 0; i < 20; i++)); do
    [ "$(managed_proc_birth "${pid}")" = "${birth}" ] || return 1
    managed_pid_read "$@" >/dev/null && return 0
    sleep 0.1
  done
  managed_pid_stop "${pid}" "${birth}" || true
  return 1
}

# 是否需要 cloudflared：当前环境显式启用 Argo，或已有 vless-argo 节点。
# 仅按需安装；已存在的可执行文件可能供其他管理器/停机隧道使用，不能推断可删除。
argo_nodes_exist() {
  [ -f "${NODES_FILE}" ] || return 1
  jq -e 'to_entries | any(.value.protocol == "vless-argo")' "${NODES_FILE}" >/dev/null 2>&1
}

argo_required() {
  if command -v auto_argo_requested >/dev/null 2>&1 && auto_argo_requested; then
    return 0
  fi
  argo_nodes_exist
}

# Keep the historical helper API without reclaiming a potentially shared dependency.
# No currently-running process does not establish exclusive ownership.
cleanup_unused_cloudflared() {
  [ -e "${CLOUDFLARED_BIN}" ] || return 0
  print_info "保留 cloudflared 共享依赖（其他管理器或已停止隧道仍可能需要）。"
  return 0
}

parse_trycloudflare_domain() {
  local log_file="$1"
  grep -aoE '[a-z0-9-]+\.trycloudflare\.com' "$log_file" 2>/dev/null | tail -n 1
}

# 从 cloudflared 日志提取失败原因（最后一条相关行），用于临时隧道重试/超时提示。
# Cloudflare 对临时隧道注册有限流（HTTP 429 Tunnelstore），旧实现只报"超时"，
# 让限流与网络/DNS 故障无法区分；提示只做分类，不改变失败语义。
cloudflared_failure_reason() {
  local log_file="$1" line
  [ -f "${log_file}" ] || return 0
  line="$(grep -aiE 'ERR|FTL|429|Too Many Requests|Tunnelstore|failed to request quick Tunnel' "${log_file}" 2>/dev/null | tail -n 1 || true)"
  [ -n "${line}" ] || return 0
  line="$(printf '%s' "${line}" | tr -d '\r' | sed 's/^[[:space:]]*//')"
  case "${line}" in
    *429*|*"Too Many Requests"*|*"too many requests"*|*"rate limit"*|*"Rate limit"*)
      printf 'Cloudflare 临时隧道注册被限流（HTTP 429）' ;;
    *Tunnelstore*|*"failed to request quick Tunnel"*)
      printf 'Cloudflare 临时隧道注册失败：%s' "${line:0:160}" ;;
    *)
      printf '%s' "${line:0:180}" ;;
  esac
}

wait_for_trycloudflare_domain() {
  local log_file="$1"
  local timeout="${2:-60}"
  local interval="${3:-2}"
  # 3.2:可传 cloudflared pid：进程假死/提前退出时立即失败，不等满 timeout（快速失败）
  local pid="${4:-}"
  local elapsed=0
  local domain=""

  while [ "${elapsed}" -lt "${timeout}" ]; do
    if [ -n "${pid}" ] && ! kill -0 "${pid}" 2>/dev/null; then
      print_warn "cloudflared 进程（pid ${pid}）已退出，停止等待临时域名。"
      return 1
    fi
    domain="$(parse_trycloudflare_domain "$log_file" || true)"
    if [ -n "$domain" ]; then
      printf '%s' "$domain"
      return 0
    fi
    sleep "${interval}"
    elapsed=$((elapsed + interval))
  done

  return 1
}

# fake-IP DNS（Clash/v2rayN 的 TUN 常用 198.18.0.0/15）会对任意域名作答，
# 这类地址不能证明域名真实存在，否则无效 Argo 域名会被误判为"已发布"。
argo_addr_is_fake_ip() {
  case "$1" in
  198.18.*|198.19.*) return 0 ;;
  *) return 1 ;;
  esac
}

# 本机解析出至少一个非 fake-IP 地址时才算真实命中。
argo_local_resolution_real() {
  local domain="$1" addr
  if command_exists getent; then
    while read -r addr _; do
      [ -n "${addr}" ] || continue
      argo_addr_is_fake_ip "${addr}" || return 0
    done < <(getent ahosts "${domain}" 2>/dev/null)
    return 1
  fi
  if command_exists host; then
    while read -r addr; do
      [ -n "${addr}" ] || continue
      argo_addr_is_fake_ip "${addr}" || return 0
    done < <(host "${domain}" 2>/dev/null | awk '/has (IPv4|IPv6) address/{print $NF}')
    return 1
  fi
  return 1
}

argo_domain_resolvable() {
  local domain="$1"
  [ -n "${domain}" ] || return 1

  # 快路径：本机确认真实解析即返回；fake-IP 应答不算（继续走 DoH 核验）。
  if argo_local_resolution_real "${domain}"; then
    return 0
  fi

  # 本地解析不可用或未命中：查公共 DoH 记录（1.1.1.1 / dns.google 双源，绕开本机负缓存）。
  # A 与 AAAA 都查：TryCloudflare 域名可能只发布 IPv6（AAAA），仅看 A 会漏判；
  # 任一类型有记录即视为已发布。
  # 语义区分：
  #   DoH 应答"无记录"（确认未发布）           -> 返回失败，调用方重试
  #   DoH 网络不可达（无法核验，如墙内环境）   -> fail-open 放行并告警，
  #     因为 cloudflared 日志已出现域名即代表边缘注册成功，此时拒绝会让
  #     弱网机器的临时隧道永远写不进域名（v0.2.19 前的故障面）
  if command_exists curl && command_exists jq; then
    # A2：2 源 × A/AAAA 四路并发核验（原串行最坏 4×6s→并行 ≈6s），
    # 语义与原实现一致：任一有记录→已发布；有应答但不含记录→未发布；
    # 全部不可达→fail-open（隧道日志已出现域名即放行，弱网不回滚）。
    local probe_tmp _f raw _i=0 _any_ok=0 _any_rec=0 _pid
    local base_url record_type
    local -a probe_pids=()
    probe_tmp="$(mktemp -d "${BASE_DIR}/.argodoh.XXXXXX" 2>/dev/null || true)"
    [ -n "${probe_tmp}" ] || probe_tmp="$(mktemp -d 2>/dev/null || true)"
    [ -n "${probe_tmp}" ] || probe_tmp="${TMPDIR:-/tmp}/argodoh.$$"
    mkdir -p "${probe_tmp}"
    for base_url in "https://1.1.1.1/dns-query?name=${domain}." "https://dns.google/resolve?name=${domain}."; do
      for record_type in A AAAA; do
        (
          cnt="$(curl -fsS --max-time 6 -H 'accept: application/dns-json' "${base_url}&type=${record_type}" 2>/dev/null | jq -r '[.Answer[]? | select(.type == 1 or .type == 28)] | length' 2>/dev/null || true)"
          if [[ "${cnt}" =~ ^[0-9]+$ ]]; then
            printf 'R%s' "${cnt}"
          else
            printf 'E'
          fi
        ) >"${probe_tmp}/${_i}" &
        probe_pids+=("$!")
        _i=$((_i + 1))
      done
    done
    # 不使用裸 wait：部分 Bash 5.2/5.3 在命令替换子 shell 中会继承父 shell
    # 的 job 表，裸 wait 对非子进程反复 ECHILD，导致 100% CPU 空转。
    for _pid in "${probe_pids[@]}"; do
      wait "${_pid}" 2>/dev/null || true
    done
    for _f in "${probe_tmp}"/*; do
      [ -f "${_f}" ] || continue
      raw="$(tr -d '\r\n' <"${_f}" 2>/dev/null || true)"
      case "${raw}" in
      R*)
        _any_ok=1
        if [ "${raw#R}" -gt 0 ] 2>/dev/null; then
          _any_rec=1
        fi
        ;;
      esac
    done
    rm -rf "${probe_tmp}"
    if [ "${_any_rec}" = "1" ]; then
      return 0
    fi
    if [ "${_any_ok}" = "1" ]; then
      return 1
    fi
    print_warn "公共 DoH 均不可达，无法核验 ${domain} 的 DNS 发布，按隧道注册结果放行。"
    return 0
  fi

  return 1
}

wait_for_trycloudflare_domain_verified() {
  local log_file="$1"
  local timeout="${2:-60}"
  local retry="${3:-1}"
  local pid="${4:-}"
  local domain attempt deadline domain_poll="${SBM_ARGO_DOMAIN_POLL:-1}" dns_poll="${SBM_ARGO_DNS_POLL:-2}"
  # domain_poll 参与整数累加（elapsed=$((elapsed + interval))），只接受正整数，
  # 避免 SBM_ARGO_DOMAIN_POLL=1.5 之类小数触发算术错误；dns_poll 仅用于 sleep，可带小数。
  [[ "${domain_poll}" =~ ^[1-9][0-9]{0,2}$ ]] || domain_poll=1
  [[ "${dns_poll}" =~ ^[0-9]+([.][0-9]+)?$ ]] || dns_poll=2

  for attempt in 0 1 2; do
    [ "${attempt}" -le "${retry}" ] || break
    domain="$(wait_for_trycloudflare_domain "${log_file}" "${timeout}" "${domain_poll}" "${pid}" || true)"
    [ -n "${domain}" ] || continue
    # NAT/弱网环境可跳过 DoH 发布核验（日志已出现域名即认为注册成功），
    # 避免个别 DNS 环境卡住安装流程。
    if [ "${SBM_ARGO_SKIP_DNS_VERIFY:-0}" = "1" ]; then
      printf '%s' "${domain}"
      return 0
    fi
    # The requested timeout also covers publication after the URL is logged.
    # Two immediate checks used to discard a registered tunnel after ~10s.
    deadline=$((SECONDS + timeout))
    while [ "$SECONDS" -lt "$deadline" ]; do
      [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || return 1
      if argo_domain_resolvable "${domain}"; then
        printf '%s' "${domain}"
        return 0
      fi
      print_warn "临时域名 ${domain} 尚未进入公共 DNS，等待发布后重试..."
      sleep "${dns_poll}"
    done
  done

  return 1
}

argo_backoff_delay() {
  local fail_count="$1"
  local delay=1 i
  for ((i = 1; i < fail_count && delay < 1800; i++)); do
    delay=$((delay * 2))
  done
  [ "${delay}" -gt 1800 ] && delay=1800
  printf '%s' "${delay}"
}

argo_edge_ip_version() {
  local has4 has6
  # 边缘 IP 族选择：双栈环境交给 cloudflared --edge-ip-version auto（3.2）；
  # 单栈环境先探测 Cloudflare 同族边缘可达性；探测失败时只在本机实际具备的
  # IP 族内判断，绝不可翻转到本机没有的族（IPv4-only 主机回退 IPv6 必现
  # "network is unreachable"，v1.5.8 实测根因）。
  has4=false
  has6=false
  has_public_ipv4 && has4=true
  has_public_ipv6 && has6=true

  if [ "${has4}" = "true" ] && [ "${has6}" = "true" ]; then
    printf 'auto'
    return 0
  fi
  if [ "${has4}" = "true" ]; then
    if probe_edge_family "4"; then
      printf '4'
    else
      print_warn "IPv4 边缘（region1.v2.argotunnel.com）不可达，本机无 IPv6，保持 IPv4 边缘。"
      printf '4'
    fi
    return 0
  fi
  if [ "${has6}" = "true" ]; then
    if probe_edge_family "6"; then
      printf '6'
    else
      print_warn "IPv6 边缘（region1.v2.argotunnel.com）不可达，本机无 IPv4，保持 IPv6 边缘。"
      printf '6'
    fi
    return 0
  fi
  printf 'auto'
}

# 探测 Cloudflare 边缘注册服务（region1.v2.argotunnel.com:443）在指定 IP 族的可达性。
# 该端点并非 HTTP 站点：curl -f 对待 TLS 握手失败会误判为不可达（HTTPS GET 语义错误，
# 实际 TCP/TLS 均可达，属正常拒绝）。改为协议无关的 TCP 层连接测试：按目标族解析出
# 地址后直接建立 TCP 连接。优先解析族内地址 + bash /dev/tcp（不依赖 nc 的 -4/-6，BusyBox
# nc 不支持族参数）；getent 无族参数（部分 busybox）时以 curl 双保险回退。
probe_edge_family() {
  local fam="$1"
  local ip
  # Bash /dev/tcp 不支持 IPv6 字面量（含冒号会语法报错），IPv6 族改走 curl --ipv6 探测。
  if [ "${fam}" = "6" ]; then
    if command_exists curl; then
      local code=""
      code="$(curl -s --ipv6 --connect-timeout 4 --max-time 6 -o /dev/null -w '%{http_code}' \
        "https://region1.v2.argotunnel.com/" 2>/dev/null || true)"
      [[ "${code}" =~ ^[1-5][0-9]{2}$ ]] && return 0
    fi
    if command_exists nc; then
      timeout 4 nc -6 -z -w 3 region1.v2.argotunnel.com 443 >/dev/null 2>&1 && return 0
    fi
    return 1
  fi
  # getent ahostsv4 返回"族内全部地址 STREAM/PROTO"行，取首个地址
  ip="$(getent "ahostsv${fam}" region1.v2.argotunnel.com 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [ -n "${ip}" ] && [[ "${ip}" != *:* ]]; then
    if command_exists timeout; then
      timeout 4 bash -c "exec 3<>/dev/tcp/${ip}/443" >/dev/null 2>&1
    else
      bash -c "exec 3<>/dev/tcp/${ip}/443" >/dev/null 2>&1
    fi
    return $?
  fi
  # getent 无族参数：退化为不限族的 TCP 握手探测（仅诊断用，不影响已锁定返回族）
  if command_exists nc; then
    timeout 4 nc -z -w 3 region1.v2.argotunnel.com 443 >/dev/null 2>&1
    return $?
  fi
  command_exists curl && curl -fsS --max-time 4 "https://region1.v2.argotunnel.com" >/dev/null 2>&1
}

# 保留调用接口，仅读取固定可信元数据，不再在线发现或降级校验。
cloudflared_latest_info() {
  local asset="${1:-}" arch version digest="${CLOUDFLARED_SHA256_OVERRIDE:-}"
  version="${CLOUDFLARED_VERSION:-${CLOUDFLARED_FALLBACK_VERSION:-}}"
  [[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || return 1
  if [ -z "$digest" ] && [ "$version" = "${CLOUDFLARED_FALLBACK_VERSION:-}" ]; then
    for arch in "${!CLOUDFLARED_ASSET[@]}"; do
      [ "${CLOUDFLARED_ASSET[$arch]}" != "$asset" ] || digest="${CLOUDFLARED_SHA256[$arch]:-}"
    done
  fi
  [[ "$digest" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  printf '%s %s' "$version" "${digest,,}"
}

cloudflared_latest_version() {
  local info
  info="$(cloudflared_latest_info "${1:-}")" || return 1
  printf '%s' "${info%% *}"
}

cloudflared_latest_digest() {
  local info
  info="$(cloudflared_latest_info "$1")" || return 1
  printf '%s' "${info#* }"
}

# ---- cloudflared 通道解析（latest 跟随官方最新，pin 严格固定） ----
cloudflared_pin_cache_file() {
  printf '%s/cloudflared-pin.env' "${BASE_DIR}"
}

# 解析官方最新 tag：优先跟随公开 releases/latest 网页重定向（无需 git），
# 失败再回退 git 协议；不调用 GitHub REST/GraphQL API。
cloudflared_latest_tag() {
  local out tag resolved
  if command_exists curl; then
    resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 \
      -o /dev/null -w '%{url_effective}' \
      "https://github.com/cloudflare/cloudflared/releases/latest" 2>/dev/null || true)"
    if [[ "$resolved" =~ ^https://github\.com/cloudflare/cloudflared/releases/tag/([0-9]{4}\.[0-9]+\.[0-9]+)$ ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  fi
  command_exists git || return 1
  out="$(timeout 25 git ls-remote --tags --refs https://github.com/cloudflare/cloudflared 2>/dev/null)" || return 1
  tag="$(printf '%s\n' "$out" |
    sed -n 's#.*refs/tags/\([0-9]\{4\}\.[0-9]\{1,\}\.[0-9]\{1,\}\)$#\1#p' |
    sort -V | tail -n 1)"
  [ -n "$tag" ] || return 1
  printf '%s' "$tag"
}

# 读取本地 pin 缓存中某版本某架构的摘要；缓存只记录我们自己下载并计算过的值。
cloudflared_cached_digest() {
  local version="$1" arch="$2" file line
  file="$(cloudflared_pin_cache_file)"
  [ -r "$file" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      "digest $version $arch "*) printf '%s' "${line##* }"; return 0 ;;
    esac
  done <"$file"
  return 1
}

# 记录摘要（同一 version+arch 覆盖，其他行保留）。
cloudflared_record_digest() {
  local version="$1" arch="$2" digest="$3" file tmp directory
  [[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || return 1
  case "$arch" in amd64|arm64|armv7|armv6) ;; *) return 1 ;; esac
  [[ "$digest" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  file="$(cloudflared_pin_cache_file)" || return 1
  [ -n "$file" ] || return 1
  directory="$(dirname "$file")" || return 1
  mkdir -p "$directory" || return 1
  tmp="$(mktemp "$directory/.cloudflared-pin.XXXXXX")" || return 1
  if [ -r "$file" ]; then
    if ! awk -v v="$version" -v a="$arch" '!($1 == "digest" && $2 == v && $3 == a)' "$file" >"$tmp"; then
      rm -f "$tmp"; return 1
    fi
  fi
  if ! printf 'digest %s %s %s\n' "$version" "$arch" "$digest" >>"$tmp" ||
     ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"; return 1
  fi
  return 0
}

cloudflared_installed_version() {
  local out
  if [ ! -x "${CLOUDFLARED_BIN}" ]; then
    printf '未安装（仅 Argo 节点需要）'
    return 0
  fi
  if [ -n "${CLOUDFLARED_VERSION_CACHE:-}" ]; then
    printf '%s' "${CLOUDFLARED_VERSION_CACHE}"
    return 0
  fi
  if command_exists timeout; then
    out="$(timeout 5 "${CLOUDFLARED_BIN}" version 2>/dev/null | head -n 1 || true)"
  else
    out="$("${CLOUDFLARED_BIN}" version 2>/dev/null | head -n 1 || true)"
  fi
  CLOUDFLARED_VERSION_CACHE="${out#cloudflared version }"
  printf '%s' "${CLOUDFLARED_VERSION_CACHE}"
}

cleanup_argo_pid() {
  local pid_file="$1"
  kill_pid_file "$pid_file"
}

stop_argo_node() {
  local tag="$1"
  kill_pid_file "${BASE_DIR}/runtime/${tag}.pid" "${CLOUDFLARED_BIN}"
}

# BUG-10：所有 cloudflared 启动点（节点隧道 / 订阅隧道 / watchdog）共用同一封装，
# 统一补 GOMEMLIMIT 与 --edge-ip-version，避免三处各写一遍导致参数漂移
# （历史事故：watchdog 拉起时漏了 edge-ip 参数，双栈机重新回落到不通的 IPv6 边缘）。
# 调用方通过 CLOUDFLARED_LAST_PID 取子进程 PID。
ensure_argo_dependency() {
  [ -x "${CLOUDFLARED_BIN}" ] && return 0
  acquire_lock || return 1
  if ! install_cloudflared_bin; then release_lock; return 1; fi
  release_lock
}

launch_cloudflared() {
  local log_file="$1"
  shift
  local -a argv=("${CLOUDFLARED_BIN}" tunnel --no-autoupdate --protocol http2 --edge-ip-version "$(argo_edge_ip_version)")
  local mem_limit gc_value
  mem_limit="$(go_mem_limit_value argo)" || return 1
  gc_value="$(resource_go_gc_value)" || return 1
  if [ -n "${mem_limit}" ]; then
    (exec_without_manager_lock env GOMEMLIMIT="${mem_limit}" GOGC="$gc_value" "${argv[@]}" "$@") >>"${log_file}" 2>&1 </dev/null &
  else
    (exec_without_manager_lock env GOGC="$gc_value" "${argv[@]}" "$@") >>"${log_file}" 2>&1 </dev/null &
  fi
  CLOUDFLARED_LAST_PID=$!
  printf '%s' "${CLOUDFLARED_LAST_PID}"
}

start_argo_node() {
  local tag="$1"
  local mode port token log_file pid_file domain

  [ -x "${CLOUDFLARED_BIN}" ] || install_cloudflared_bin || return 1
  mode="$(node_value "$tag" "argo_mode")"
  port="$(node_value "$tag" "port")"
  log_file="${BASE_DIR}/logs/${tag}.cloudflared.log"
  pid_file="${BASE_DIR}/runtime/${tag}.pid"

  stop_argo_node "$tag" || return 1
  : >"${log_file}" || return 1
  chmod 600 "${log_file}" || return 1

  # token 模式的 endpoint_domain 是安装时提供的不变值：不得清空，
  # 否则每次服务重启后固定隧道链接会显示"尚未分配"（v0.2.18 回归）
  if [ "${mode}" != "token" ]; then
    # 启动前清空旧域名：临时隧道失败时分享链接不再显示失效地址
    json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
  fi

  if [ "${mode}" = "token" ]; then
    token="$(secret_value "$tag" "argo_token")"
    # token 经环境变量传入，避免明文出现在进程命令行（ps 可见）
    TUNNEL_TOKEN="${token}" launch_cloudflared "${log_file}" run >/dev/null || return 1
    write_pid_file "${pid_file}" "${CLOUDFLARED_LAST_PID}" || return 1
    sleep "${SBM_ARGO_START_SETTLE:-1}"
    if ! argo_node_is_running "$tag"; then
      cleanup_argo_pid "${pid_file}"
      print_err "Argo 固定隧道启动后已退出。"
      return 1
    fi
    # L13：token 模式下 cloudflared 全程静默（无 trycloudflare 域名可展示），
    # 对 endpoint_domain:443 快速探测一次给安装者即时反馈；刚启动时公网解析未就绪
    # 属正常，仅告警不阻断。
    if domain="$(node_value "$tag" "endpoint_domain" 2>/dev/null || true)" && [ -n "${domain}" ] && probe_tcp_port "${domain}" 443 3; then
      print_ok "Argo 固定隧道已启动（${domain}:443 可达）。"
    else
      print_warn "Argo 固定隧道进程已拉起${domain:+（域名 ${domain}）}，尚未通过本地 443 探测——公网发布可能需要数十秒，稍后可运行 status 复核。"
    fi
    return 0
  fi

  # 临时隧道：Cloudflare 偶发 429（Tunnelstore 限流）会让 cloudflared 秒退。
  # 进程异常快速退出时按 SBM_ARGO_QUICK_BACKOFF×尝试次数 退避后重试
  # （最多 SBM_ARGO_QUICK_RETRIES 次额外尝试，默认 2）；若进程仍活着只是
  # 域名/DNS 未就绪（已等满 60s 窗口）则不重试，避免重复注册占额度。
  local _pid attempt quick_retries quick_backoff _delay domain="" failed_reason=""
  quick_retries="${SBM_ARGO_QUICK_RETRIES:-2}"
  [[ "${quick_retries}" =~ ^[0-9]{1,2}$ ]] || quick_retries=2
  quick_backoff="${SBM_ARGO_QUICK_BACKOFF:-4}"
  [[ "${quick_backoff}" =~ ^[1-9][0-9]{0,2}$ ]] || quick_backoff=4
  for ((attempt = 1; attempt <= quick_retries + 1; attempt++)); do
    : >"${log_file}" || return 1
    chmod 600 "${log_file}" || return 1
    launch_cloudflared "${log_file}" --url "http://127.0.0.1:${port}" >/dev/null || return 1
    _pid="${CLOUDFLARED_LAST_PID}"
    write_pid_file "${pid_file}" "${_pid}" || return 1
    # 等待域名出现且确认公共 DNS 已发布（DoH 核验，防"看似成功实则不可解析"）；
    # 传入 pid：进程假死/提前退出时快速失败，不等满 60s 超时
    domain="$(wait_for_trycloudflare_domain_verified "${log_file}" 60 1 "${_pid}" || true)"
    if [ -n "${domain}" ]; then
      if argo_node_is_running "$tag" && json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "${domain}"; then
        return 0
      fi
      cleanup_argo_pid "${pid_file}"
      print_err "临时 Argo 隧道 ${tag} 的进程已退出，域名 ${domain} 未保存，节点暂不可用。"
      return 1
    fi
    failed_reason="$(cloudflared_failure_reason "${log_file}")"
    # 进程已退出才值得快速重试；仍存活说明是域名/DNS 发布超时，再等同一进程无意义。
    argo_node_is_running "$tag" || cleanup_argo_pid "${pid_file}"
    if [ "${attempt}" -le "${quick_retries}" ] && ! argo_node_is_running "$tag"; then
      _delay=$((quick_backoff * attempt))
      print_warn "临时 Argo 隧道 ${tag} 未就绪（第 ${attempt}/${quick_retries} 次失败）${failed_reason:+：${failed_reason}}；${_delay}s 后重试。"
      sleep "${_delay}"
      continue
    fi
    break
  done
  cleanup_argo_pid "${pid_file}"
  json_set_field "${NODES_FILE}" "${tag}" "endpoint_domain" "" 2>/dev/null || true
  print_err "等待 ${tag} 的临时 Argo 域名超时（含 DNS 发布确认）${failed_reason:+：${failed_reason}}。"
  return 1
}

restart_all_argo_nodes() {
  # 9.3:jq 批量化——一次 bulk 拿到全部 (tag, protocol)，替代逐 tag node_value
  # node_meta_bulk 输出 4 列(key/protocol/port/argo_mode)：用占位列吸收多余字段，
  # 否则尾列拼接进 protocol 导致永远匹配不上 vless-argo（F-09）
  local tag protocol _port _argo failed=0
  while IFS=$'\t' read -r tag protocol _port _argo; do
    [ -n "${tag}" ] || continue
    if [ "${protocol}" = "vless-argo" ]; then
      # 继续尝试其余隧道，但任何失败都向事务调用方传播。
      start_argo_node "$tag" || { print_warn "Argo 隧道 ${tag} 启动失败。"; failed=1; }
    fi
  done < <(node_meta_bulk)
  return "$failed"
}
