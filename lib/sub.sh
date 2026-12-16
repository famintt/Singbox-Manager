#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

# 订阅链接（测试版）：
#   - 只在 127.0.0.1 上跑一个静态 HTTP 服务（darkhttpd / python3 -m http.server）；
#   - 用第二个 cloudflared 临时隧道把它暴露成 https://<random>.trycloudflare.com/<token>.txt；
#   - token 为 32 位随机 hex，路径不可猜；订阅内容是全部节点链接的 base64。
#   - 不占用 NAT 机的公网端口：本地端口仅 loopback，公网走 Cloudflare 443。

sub_dir() { printf '%s/sub' "${BASE_DIR}"; }
# SEC-01：公网静态服务只暴露 public 子目录。token、links.txt、url、.report-* 这些
# 含凭据/明文节点的文件必须留在 0700 的私有目录里，不能与 index.html 同目录对外。
sub_public_dir() { printf '%s/public' "$(sub_dir)"; }
sub_url_file() { printf '%s/url' "$(sub_dir)"; }
sub_http_log() { printf '%s/sub-http.log' "${LOG_DIR}"; }
sub_tunnel_log() { printf '%s/sub.cloudflared.log' "${LOG_DIR}"; }
sub_http_pid_file() { printf '%s/sub-http.pid' "${RUNTIME_DIR}"; }
sub_tunnel_pid_file() { printf '%s/sub-tunnel.pid' "${RUNTIME_DIR}"; }

sub_enabled() {
  case "$(manager_env_or_setting "sub" "")" in
  1 | on | yes | true) return 0 ;;
  esac
  [ "$(get_setting "sub_enabled" "0")" = "1" ]
}

sub_mode() {
  local mode
  mode="$(manager_env_or_setting "sub_mode" "temp")"
  case "${mode}" in
  worker | substore | temp) printf '%s' "${mode}" ;;
  *) printf 'temp' ;;
  esac
}

# Bearer 和节点内容只通过 HTTPS 发送。HTTP 必须显式启用且目标是字面 loopback；
# 拒绝 userinfo、query、fragment 和控制字符，避免 URL 中藏入秘密/混淆 authority。
sub_validate_base_url() {
  local base="$1" rest authority host port=''
  [ -n "$base" ] || return 1
  case "$base" in
    *[[:space:][:cntrl:]]* | *'\'* | *'@'* | *'?'* | *'#'*) return 1 ;;
  esac
  case "$base" in https://* | http://*) ;; *://*) return 1 ;; *) base="https://$base" ;; esac
  rest="${base#*://}"; authority="${rest%%/*}"
  if [[ "$authority" =~ ^\[([[:xdigit:]:]+)\](:([0-9]+))?$ ]]; then
    host="[${BASH_REMATCH[1]}]"; port="${BASH_REMATCH[3]}"
    [[ "$host" == *:* ]] || return 1
  elif [[ "$authority" =~ ^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)(:([0-9]+))?$ ]]; then
    host="${BASH_REMATCH[1],,}"; port="${BASH_REMATCH[4]}"
  else return 1; fi
  if [ -n "$port" ]; then
    [ "${#port}" -le 5 ] && [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ] || return 1
  fi
  if [[ "$base" == http://* ]]; then
    [ "$(manager_env_or_setting sub_allow_http_loopback 0)" = 1 ] || return 1
    case "$host" in 127.0.0.1 | localhost | '[::1]') ;; *) return 1 ;; esac
  fi
  printf '%s' "${base%/}"
}
sub_worker_base() {
  sub_validate_base_url "$(manager_env_or_setting sub_domain '')"
}

# A05：上报（写）与订阅读取（读）分离。只给读取方 sub_read_token 时，
# 拿到该 token 的人不能反向覆盖/篡改本机上报内容。
sub_report_token() {
  local t
  t="$(manager_env_or_setting "sub_report_token" "")"
  [ -n "${t}" ] && {
    printf '%s' "${t}"
    return 0
  }
  manager_env_or_setting "sub_token" ""
}

sub_read_token() {
  local t
  t="$(manager_env_or_setting "sub_read_token" "")"
  [ -n "${t}" ] && {
    printf '%s' "${t}"
    return 0
  }
  manager_env_or_setting "sub_token" ""
}

sub_worker_token() {
  sub_report_token
}

sub_token_is_split() {
  [ -n "$(manager_env_or_setting "sub_report_token" "")" ] &&
    [ -n "$(manager_env_or_setting "sub_read_token" "")" ]
}

# 独立于显示名/旧 slug 的稳定身份；第一次以 noclobber 发布，避免并发生成不同 ID。
# 已配置 sub_machine 仍作为路由别名使用，不自动迁移/重命名远端数据。
sub_machine_id() {
  local id file dir
  id="$(get_setting sub_machine_id '')"
  if [ -n "$id" ]; then
    [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{7,127}$ ]] || return 1
    printf '%s' "$id"; return 0
  fi
  dir="$(sub_dir)"; file="$dir/machine-id"
  ensure_dir_mode "$dir" 700 || return 1
  if [ ! -e "$file" ]; then
    id="sbm-$(generate_hex 16)" || return 1
    [[ "$id" =~ ^sbm-[0-9a-f]{32}$ ]] || return 1
    (umask 077; set -o noclobber; printf '%s\n' "$id" >"$file") 2>/dev/null || [ -e "$file" ] || return 1
  fi
  [ ! -L "$file" ] && [ -f "$file" ] && [ -r "$file" ] || return 1
  id="$(cat -- "$file")" || return 1
  [[ "$id" =~ ^sbm-[0-9a-f]{32}$ ]] || return 1
  chmod 600 "$file" || return 1
  set_setting sub_machine_id "$id" || return 1
  printf '%s' "$id"
}
# 迁移证据只从当前用户私有的常规文件读取，符号链接/可被其他用户读写的缓存不可信。
sub_route_state_file_safe() {
  local file="$1" owner mode
  [ ! -L "$file" ] && [ -f "$file" ] && [ -r "$file" ] || return 1
  owner="$(stat -c %u -- "$file" 2>/dev/null)" && mode="$(stat -c %a -- "$file" 2>/dev/null)" || return 1
  [[ "$owner" =~ ^[0-9]+$ && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
  [ "$owner" = "$EUID" ] && [ "$((8#$mode & 077))" -eq 0 ]
}
# 返回 0=相符的旧缓存，1=没有 URL，2=有历史但证据不可信。永不打印 URL/token。
sub_cached_route_url() {
  local file cached='' saved present=0 size
  file="$(sub_url_file)"; saved="$(get_setting sub_url '')" || return 2
  if [ -e "$file" ] || [ -L "$file" ]; then
    sub_route_state_file_safe "$file" || return 2
    size="$(wc -c <"$file")" || return 2
    [ "$size" -gt 0 ] && [ "$size" -le 8192 ] || return 2
    cached="$(cat -- "$file")" || return 2
    [ -n "$cached" ] || return 2
    present=1
  fi
  if [ -n "$saved" ]; then
    [ "$present" = 0 ] || [ "$cached" = "$saved" ] || return 2
    cached="$saved"; present=1
  fi
  [ "$present" = 1 ] || return 1
  [ "${#cached}" -le 8192 ] || return 2
  case "$cached" in *[[:space:][:cntrl:]]* | *'\'*) return 2 ;; esac
  printf '%s' "$cached"
}
sub_machine_legacy_alias() {
  local cached rc=0 key previous mode base prefix rest alias read_token hash
  cached="$(sub_cached_route_url)" || rc=$?
  if [ "$rc" = 1 ]; then
    # 丢了 URL 的成功状态也不是新安装，不得静默另开 ID 路由。
    for key in sub_hash sub_links_hash; do [ -z "$(get_setting "$key" '')" ] || return 2; done
    for previous in "$(sub_dir)/last-uploaded.txt" "$(sub_dir)"/last-uploaded.*.txt; do
      [ ! -e "$previous" ] && [ ! -L "$previous" ] || return 2
    done
    return 1
  fi
  [ "$rc" = 0 ] || return 2
  mode="$(sub_mode)"
  case "$mode" in
    worker)
      base="$(sub_worker_base)" || return 2
      prefix="$base/sub/"; [[ "$cached" == "$prefix"* ]] || return 2
      rest="${cached#"$prefix"}"; alias="${rest%%/*}"
      [[ "$alias" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || return 2
      read_token="$(sub_read_token)"; [ -n "$read_token" ] || read_token="$(sub_worker_token)"
      [ -n "$read_token" ] && [ "$cached" = "$prefix$alias/$(url_encode "$read_token")" ] || return 2
      hash="$(get_setting sub_hash '')"; [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 2
      ;;
    substore)
      # native 的下载链接可能只含 opaque token，不能据此推断 source id。
      case "$(substore_api)" in official | '') ;; *) return 2 ;; esac
      [ "$(manager_env_or_setting sub_shared '')" != 1 ] || return 2
      base="$(substore_base)" || return 2
      prefix="$base/download/"; [[ "$cached" == "$prefix"* ]] || return 2
      rest="${cached#"$prefix"}"; alias="${rest%%\?*}"
      [[ "$alias" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || return 2
      [ "$cached" = "$prefix$alias?target=$(url_encode "$(substore_target)")" ] || return 2
      # 旧成功本机快照及保存 hash 把目标缓存与本机历史相互绑定。
      hash="$(get_setting sub_links_hash '')"; [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 2
      previous="$(substore_last_uploaded_file)"
      sub_route_state_file_safe "$previous" && [ "$(sub_content_hash "$previous")" = "$hash" ] || return 2
      substore_import_legacy_snapshot "$alias" "$previous" "$hash" || return 2
      ;;
    *) return 2 ;;
  esac
  set_setting sub_machine "$alias" || return 2
  printf '%s' "$alias"
}
# New explicit aliases are validated before storage, tunnel or report mutations.
# Historical saved aliases retain the old slug migration behavior below.
sub_machine_normalize_explicit() {
  local value="$1"
  value="${value,,}"
  [[ "$value" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || return 1
  printf '%s' "$value"
}
sub_machine_preflight() {
  local normalized
  [ -n "${sub_machine:-}" ] || return 0
  normalized="$(sub_machine_normalize_explicit "$sub_machine")" || {
    print_err 'sub_machine 无效：需 1–64 位 ASCII 字母、数字或连字符，首位必须为字母或数字。'
    return 2
  }
  if [ "$normalized" != "$sub_machine" ]; then print_info '订阅机器 ID 已规范为小写。'; fi
  export sub_machine="$normalized"
}
sub_machine() {
  local raw rc=0
  if [ -n "${sub_machine:-}" ]; then sub_machine_normalize_explicit "$sub_machine"; return; fi
  raw="$(get_setting sub_machine '')" || return 1
  if [ -n "$raw" ]; then
    # 与旧版相同的显式 slug 规则；已保存的旧别名继续定位原订阅。
    raw="$(printf '%s' "$raw" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
    [ -n "$raw" ] || raw=node
    printf '%s' "${raw:0:64}"; return 0
  fi
  raw="$(sub_machine_legacy_alias)" || rc=$?
  case "$rc" in
    0) printf '%s' "$raw" ;;
    1) sub_machine_id ;;
    *) print_err '已有订阅状态但无法验证旧后端/目标归属；已保留旧缓存并拒绝切换路由，请显式配置正确的 sub_machine。'; return 1 ;;
  esac
}

sub_content_hash() {
  local file="$1"
  if command_exists sha256sum; then
    sha256sum "${file}" | awk '{print $1}'
  elif command_exists shasum; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    openssl dgst -sha256 "${file}" | awk '{print $NF}'
  fi
}

# 上报到 sub-worker；成功时写入固定订阅链接。
sub_report() {
  local base token read_token machine file url header_file response_file status hash links_hash manual receipt expected_hash
  base="$(sub_worker_base)" || {
    print_err "订阅后端地址无效；需要 HTTPS，HTTP loopback 须显式 sub_allow_http_loopback=1。"
    return 1
  }
  token="$(sub_worker_token)"
  [ -n "${token}" ] || {
    print_err "订阅设置缺少上报密钥（sub_report_token 或 sub_token）。"
    return 1
  }
  if ! sub_token_is_split; then
    print_warn "当前仅配置了单一 sub_token（读写同权）。建议分别设置 sub_report_token/sub_read_token。"
  fi
  sub_machine_preflight || return $?
  sub_machine_id >/dev/null || { print_err "无法保存订阅稳定机器 ID。"; return 1; }
  machine="$(sub_machine)" || return 1
  file="$(sub_file)"
  [ -s "${file}" ] || {
    print_err "订阅文件不存在：${file}"
    return 1
  }
  command_exists curl || {
    print_err "订阅上报需要 curl。"
    return 1
  }

  header_file="$(mktemp "$(sub_dir)/.report-header.XXXXXX")" || return 1
  response_file="$(mktemp "$(sub_dir)/.report-response.XXXXXX")" || {
    rm -f "${header_file}"
    return 1
  }
  chmod 600 "${header_file}" "${response_file}"
  # token 不进入 argv，避免 ps 可见
  printf 'Authorization: Bearer %s\nContent-Type: text/plain\n' "${token}" >"${header_file}"

  status="$(curl -sS --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 30 \
    -o "${response_file}" -w '%{http_code}' \
    -X POST -H "@${header_file}" --data-binary "@${file}" \
    "${base}/api/v1/report/${machine}" 2>/dev/null || true)"
  if [ "${status}" != "200" ]; then
    print_err "订阅上报失败（HTTP ${status:-000}）；响应内容不写入默认日志。"
    sub_diagnostic_summary response "$response_file"
    sub_debug_capture "$file" "$response_file" || true
    rm -f "${header_file}" "${response_file}"
    return 1
  fi

  # Keep only the backend outcome fields, never arbitrary response text or secrets.
  expected_hash="$(tr -d '[:space:]' <"$file" | sub_content_hash /dev/stdin)" || { rm -f "$header_file" "$response_file"; return 1; }
  if ! jq -es --arg hash "$expected_hash" 'length == 1 and (.[0] | type == "object" and .ok == true and .hash == $hash and
      (.manual | type == "boolean") and (.changed | type == "boolean") and
      (if .changed then (.nodes | type == "number" and . >= 0 and . == floor) else true end))' "$response_file" >/dev/null 2>&1; then
    print_err "订阅上报回执无效或内容摘要不匹配；HTTP 200 不代表保存成功。"
    rm -f "$header_file" "$response_file"
    return 1
  fi
  receipt="$(sub_dir)/report-receipt.json"
  jq '{ok,changed,hash,nodes,manual}' "$response_file" >"$receipt" || { rm -f "$header_file" "$response_file"; return 1; }
  chmod 600 "$receipt"
  manual="$(jq -r .manual "$receipt")"
  set_setting sub_report_manual "$manual" || true
  hash="$(sub_content_hash "${file}" 2>/dev/null || true)"
  links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
  # A05：订阅 URL 给客户端「读」用读 token；POST 上报仍用写 token，
  # 两者分离后拿到订阅 URL 的人无法覆盖/篡改本机上报内容。
  read_token="$(sub_read_token)"
  [ -n "${read_token}" ] || read_token="${token}"
  url="${base}/sub/${machine}/$(url_encode "${read_token}")"
  printf '%s\n' "${url}" >"$(sub_url_file)"
  chmod 600 "$(sub_url_file)"
  set_setting "sub_url" "${url}" || true
  set_setting "sub_hash" "${hash}" || true
  set_setting "sub_links_hash" "${links_hash}" || true
  set_setting "sub_machine" "${machine}" || true
  rm -f "${header_file}" "${response_file}"
  if [ "$manual" = true ]; then
    print_warn "自动上报已保存；当前订阅使用人工覆盖内容，自动节点尚未对客户端生效。请在订阅后台核对人工覆盖。"
  fi
  print_ok "订阅已上报：${url}"
  printf '原始兼容链接：%s?format=links\n' "$url"
  printf 'Clash（含 Snell）：%s?format=clash&snell=all\n' "$url"
  return 0
}

sub_local_port() {
  local port
  port="$(manager_env_or_setting "sub_port" "18080")"
  if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
    port=18080
  fi
  printf '%s' "${port}"
}

sub_token() {
  local dir token_file token
  dir="$(sub_dir)"
  token_file="${dir}/token"
  ensure_dir_mode "${dir}" 700
  if [ ! -s "${token_file}" ]; then
    generate_hex 16 >"${token_file}"
    chmod 600 "${token_file}"
  fi
  token="$(tr -d '\r\n' <"${token_file}")"
  if ! [[ "${token}" =~ ^[0-9a-f]{32}$ ]]; then
    generate_hex 16 >"${token_file}"
    chmod 600 "${token_file}"
    token="$(tr -d '\r\n' <"${token_file}")"
  fi
  printf '%s' "${token}"
}

# 对外发布体放在 public 子目录；HTTP 服务根目录即该目录。
sub_file() {
  printf '%s/%s.txt' "$(sub_public_dir)" "$(sub_token)"
}

# 明文节点链接是订阅的唯一可信源；<token>.txt 只是由它派生出的 base64 上传体。
sub_links_file() {
  printf '%s/links.txt' "$(sub_dir)"
}

# 生成订阅内容：节点链接一行一个，再整体 base64（订阅客户端标准格式）。
sub_build_file() {
  local dir pub token tmp links_tmp public_ip
  dir="$(sub_dir)"
  pub="$(sub_public_dir)"
  ensure_dir_mode "${dir}" 700
  ensure_dir_mode "${pub}" 700
  token="$(sub_token)"
  # 串行探测：避免在部分 Alpine/Bash 组合下，命令替换内的并行 wait 反复空转。
  public_ip="$(SBM_IP_PROBE_PARALLEL=0 share_endpoint)" || return 1
  tmp="$(mktemp "${pub}/.sub.XXXXXX")" || return 1
  links_tmp="$(mktemp "${dir}/.links.XXXXXX")" || {
    rm -f "${tmp}"
    return 1
  }

  if ! share_link_lines "$public_ip" >"$links_tmp" || [ ! -s "${links_tmp}" ]; then
    rm -f "${tmp}" "${links_tmp}"
    print_warn "当前没有可写入订阅的节点。"
    return 1
  fi
  base64 <"${links_tmp}" | tr -d '\n' >"${tmp}"
  printf '\n' >>"${tmp}"
  chmod 600 "${tmp}" "${links_tmp}"
  mv -f "${links_tmp}" "${dir}/links.txt"
  mv -f "${tmp}" "${pub}/${token}.txt"
  chmod 600 "${dir}/links.txt" "${pub}/${token}.txt"
  # 私有目录里不应残留旧版放在同一层的上传体
  rm -f "${dir}/${token}.txt" 2>/dev/null || true
  return 0
}

# SEC-01/BUG-10：确认 PID 确实是本实例的静态服务（darkhttpd/python http.server）
# 且仍监听我们的 loopback 端口，避免 PID 复用误杀或把旧服务当成已启动。
sub_http_process_ok() {
  local pid="$1" port="$2" cmdline=""
  [ -n "${pid}" ] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  if [ -d /proc ]; then
    cmdline=" $(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true) "
    case "${cmdline}" in
    *"darkhttpd"*" --port ${port} "*" --addr 127.0.0.1 "* | *"http.server ${port} "*" --bind 127.0.0.1 "*) ;;
    *) return 1 ;;
    esac
  fi
  return 0
}

sub_http_start() {
  local dir pub port log pid_file pid
  dir="$(sub_dir)"
  pub="$(sub_public_dir)"
  port="$(sub_local_port)"
  log="$(sub_http_log)"
  pid_file="$(sub_http_pid_file)"
  ensure_dir_mode "${dir}" 700
  ensure_dir_mode "${pub}" 700
  ensure_dir_mode "${LOG_DIR}" 700
  ensure_dir_mode "${RUNTIME_DIR}" 700
  if [ "${SBM_TEST_MODE:-0}" != 1 ] && id singbox-manager >/dev/null 2>&1; then prepare_service_permissions || return 1; fi
  # 防止目录列表泄露 token 文件名（darkhttpd 在无 index 时会列目录）
  printf 'not found\n' >"${pub}/index.html"
  chmod 600 "${pub}/index.html"

  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  if sub_http_process_ok "${pid}" "${port}"; then
    return 0
  fi
  # 旧实例（含上一版本把整个 sub/ 目录暴露出去的进程）先停掉，再以 public 根启动
  [ -n "${pid}" ] && kill_pid_file "${pid_file}" "" >/dev/null 2>&1 || true

  if ! command_exists darkhttpd && command_exists apk; then
    declare -F dependency_baseline_capture >/dev/null 2>&1 && dependency_baseline_capture darkhttpd || true
    apk add --no-cache darkhttpd >/dev/null 2>&1 || true
    if command_exists darkhttpd && declare -F dependency_record_package >/dev/null 2>&1; then
      dependency_record_package darkhttpd || true
    fi
  fi

  if command_exists darkhttpd; then
    (exec_without_manager_lock darkhttpd "${pub}" --port "${port}" --addr 127.0.0.1) \
      >>"${log}" 2>&1 </dev/null &
  elif command_exists python3; then
    (exec_without_manager_lock python3 -m http.server "${port}" --bind 127.0.0.1 --directory "${pub}") \
      >>"${log}" 2>&1 </dev/null &
  else
    print_err "订阅服务需要 darkhttpd 或 python3，当前系统均不可用。"
    return 1
  fi
  pid=$!
  write_pid_file "${pid_file}" "${pid}"
  sleep 1
  if ! sub_http_process_ok "${pid}" "${port}"; then
    rm -f "${pid_file}"
    print_err "订阅 HTTP 服务启动失败，日志：${log}"
    return 1
  fi
  return 0
}

sub_tunnel_start() {
  local port log pid_file pid domain token url
  port="$(sub_local_port)"
  log="$(sub_tunnel_log)"
  pid_file="$(sub_tunnel_pid_file)"
  ensure_dir_mode "${LOG_DIR}" 700
  ensure_dir_mode "${RUNTIME_DIR}" 700
  if [ "${SBM_TEST_MODE:-0}" != 1 ] && id singbox-manager >/dev/null 2>&1; then prepare_service_permissions || return 1; fi

  pid="$(read_pid_file "${pid_file}" 2>/dev/null || true)"
  if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null && [ -s "$(sub_url_file)" ]; then
    return 0
  fi
  if [ -n "${pid}" ]; then
    kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}" >/dev/null 2>&1 || true
  fi

  if [ ! -x "${CLOUDFLARED_BIN}" ]; then
    install_cloudflared_bin || return 1
  fi

  # 与 start_argo_node 相同的快退重试：Cloudflare 429 限流会令 cloudflared
  # 秒退，历史只报一次"启动失败"并退出；有限退避重试并带出日志原因。
  local attempt quick_retries quick_backoff _delay failed_reason="" domain=""
  quick_retries="${SBM_ARGO_QUICK_RETRIES:-2}"
  [[ "${quick_retries}" =~ ^[0-9]{1,2}$ ]] || quick_retries=2
  quick_backoff="${SBM_ARGO_QUICK_BACKOFF:-4}"
  [[ "${quick_backoff}" =~ ^[1-9][0-9]{0,2}$ ]] || quick_backoff=4
  for ((attempt = 1; attempt <= quick_retries + 1; attempt++)); do
    : >"${log}"
    chmod 600 "${log}"
    launch_cloudflared "${log}" --url "http://127.0.0.1:${port}" >/dev/null
    pid="${CLOUDFLARED_LAST_PID}"
    write_pid_file "${pid_file}" "${pid}"
    # 订阅隧道只用于测试分发，域名出现在 cloudflared 日志即可；跳过 DoH
    # 发布核验，避免弱网/NAT DNS 与 Bash 子 shell wait 组合卡住。
    domain="$(SBM_ARGO_SKIP_DNS_VERIFY=1 wait_for_trycloudflare_domain_verified "${log}" 60 1 "${pid}" || true)"
    [ -n "${domain}" ] && break
    failed_reason="$(cloudflared_failure_reason "${log}")"
    # 与 start_argo_node 一致：只有进程提前退出（如 429 秒退）才快速重试；
    # 进程仍存活却 60s 没写出域名时，杀进程直接报错，避免无意义地再等 N 轮。
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}" >/dev/null 2>&1 || true
      break
    fi
    kill_pid_file "${pid_file}" "${CLOUDFLARED_BIN}" >/dev/null 2>&1 || true
    if [ "${attempt}" -le "${quick_retries}" ]; then
      _delay=$((quick_backoff * attempt))
      print_warn "订阅临时隧道未就绪（第 ${attempt} 次尝试）${failed_reason:+：${failed_reason}}；${_delay}s 后重试。"
      sleep "${_delay}"
    fi
  done
  if [ -z "${domain}" ]; then
    print_err "订阅临时隧道启动失败${failed_reason:+（${failed_reason}）}，日志：${log}"
    return 1
  fi

  token="$(sub_token)"
  url="https://${domain}/${token}.txt"
  printf '%s\n' "${url}" >"$(sub_url_file)"
  chmod 600 "$(sub_url_file)"
  set_setting "sub_domain" "${domain}" || true
  set_setting "sub_url" "${url}" || true
  print_ok "订阅链接已生成：${url}"
  return 0
}

sub_stop_local_processes() {
  local pid port
  pid="$(read_pid_file "$(sub_http_pid_file)" 2>/dev/null || true)"
  port="$(sub_local_port)"
  if sub_http_process_ok "${pid}" "${port}"; then
    kill_pid_file "$(sub_http_pid_file)" "" >/dev/null 2>&1 || true
  else
    rm -f "$(sub_http_pid_file)"
  fi
  kill_pid_file "$(sub_tunnel_pid_file)" "${CLOUDFLARED_BIN}" >/dev/null 2>&1 || true
}

sub_start() {
  sub_machine_preflight || return $?
  sub_build_file || return 1
  if [ "$(sub_mode)" = "worker" ]; then
    sub_report || return 1
    sub_stop_local_processes || true
    return 0
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    # 失败/迁移歧义不得删除已缓存路由；调用方用返回值判断本次上报失败。
    sub_report_substore || return 1
    sub_stop_local_processes || true
    return 0
  fi
  sub_http_start || return 1
  sub_tunnel_start || return 1
  if [ -s "$(sub_url_file)" ]; then
    print_ok "订阅链接：$(cat "$(sub_url_file)")"
  fi
  return 0
}

sub_stop() {
  # 只停本实例记录在案的进程（PID 文件 + 命令行/端口核验），不做全机 pkill。
  sub_stop_local_processes
  rm -f "$(sub_url_file)"
}

sub_url() {
  if [ "$(sub_mode)" = "substore" ] || [ "$(sub_mode)" = "worker" ]; then
    if [ ! -s "$(sub_url_file)" ]; then
      sub_start >/dev/null 2>&1 || {
        print_err "订阅链接生成失败。"
        return 1
      }
    fi
    cat "$(sub_url_file)"
    return 0
  fi
  if [ ! -s "$(sub_url_file)" ] || ! kill -0 "$(read_pid_file "$(sub_tunnel_pid_file)" 2>/dev/null || echo 0)" 2>/dev/null; then
    sub_start >/dev/null 2>&1 || {
      print_err "订阅链接启动失败。"
      return 1
    }
  fi
  cat "$(sub_url_file)"
}

sub_status() {
  local url
  url="$(cat "$(sub_url_file)" 2>/dev/null || true)"
  echo "订阅服务：$(sub_enabled && echo 已启用 || echo 未启用)"
  echo "订阅模式：$(sub_mode)"
  if [ "$(sub_mode)" = "worker" ]; then
    echo "Worker 域名：$(sub_worker_base 2>/dev/null || echo 未配置)"
    echo "订阅机器：$(sub_machine)"
    echo "订阅链接：${url:-未生成}"
    return 0
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    echo "Sub-Store 后端：$(substore_base 2>/dev/null || echo 未配置)"
    echo "订阅机器：$(sub_machine)"
    local collection
    collection="$(substore_collection)"
    if [ -n "${collection}" ]; then echo "组合订阅（分组）：${collection}"; fi
    echo "上报目标：$(substore_target)"
    echo "订阅链接：${url:-未生成}"
    return 0
  fi
  echo "HTTP 端口：127.0.0.1:$(sub_local_port)"
  echo "HTTP 进程：$([ -n "$(read_pid_file "$(sub_http_pid_file)" 2>/dev/null || true)" ] && echo running || echo stopped)"
  echo "隧道进程：$([ -n "$(read_pid_file "$(sub_tunnel_pid_file)" 2>/dev/null || true)" ] && echo running || echo stopped)"
  echo "订阅链接：${url:-未生成}"
}

ensure_sub() {
  sub_enabled || return 0
  sub_machine_preflight || return $?
  # BUG-10：内容生成失败时不得上报——否则会把上一轮的旧 links.txt 当成新内容
  # 推送到 Worker（hash 未变还会静默跳过），节点增删后订阅长期不同步。
  if ! sub_build_file; then
    print_warn "订阅内容生成失败（可能暂无节点），已跳过本轮上报。"
    return 1
  fi
  if [ "$(sub_mode)" = "worker" ]; then
    local links_hash
    links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
    # 以 links.txt（明文节点列表）为唯一变化判断源；内容没变就不产生任何上报。
    # 首次安装或上次上报失败时没有 sub_links_hash，会强制补报一次。
    if [ ! -s "$(sub_url_file)" ] || [ -z "${links_hash}" ] || [ "${links_hash}" != "$(get_setting "sub_links_hash" "")" ]; then
      sub_report || return 1
    fi
    return 0
  fi
  if [ "$(sub_mode)" = "substore" ]; then
    local links_hash
    links_hash="$(sub_content_hash "$(sub_links_file)" 2>/dev/null || true)"
    # 以 links.txt 为唯一变化判断源；内容没变就不重复写 Sub-Store。
    if [ ! -s "$(sub_url_file)" ] || [ -z "${links_hash}" ] || [ "${links_hash}" != "$(get_setting "sub_links_hash" "")" ]; then
      sub_report_substore || return 1
    fi
    return 0
  fi
  sub_http_start || return 1
  sub_tunnel_start || return 1
  return 0
}
