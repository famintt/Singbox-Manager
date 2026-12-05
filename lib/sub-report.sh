#!/usr/bin/env bash
# lib/sub-report.sh — Sub-Store 上报（sbm）。
# 参考 Sub-Store API：GET 默认返回 success(res, sub)，raw 才返回裸对象；
# PATCH 返回 success(res, newSub)，创建撞键为 DUPLICATE_KEY。
substore_base() {
  sub_validate_base_url "$(manager_env_or_setting sub_domain '')"
}
substore_token() { manager_env_or_setting sub_token ''; }
substore_api() { manager_env_or_setting sub_api official; }
substore_target() { manager_env_or_setting sub_target SingBox; }
# 官方 Sub-Store 的生产器名称区分大小写（SingBox 不是合法 target，只能是
# sing-box/singbox）；这里把界面里的写法统一折算成官方值。
# 返回空串表示 auto：不写 target 参数，由后端按客户端 UA 自动选择。
substore_official_target() {
  local target="${sub_target:-}"
  if [ -z "$target" ] && [ -r "${SETTING_FILE:-}" ]; then
    target="$(jq -r '.sub_target // empty' "${SETTING_FILE}" 2>/dev/null | tr -d '\r')" || target=""
  fi
  [ -n "$target" ] || target='SingBox'
  case "$target" in
  auto | AUTO | Auto | ua | UA) printf '%s' '' ;;
  SingBox | singbox | sing-box) printf 'sing-box' ;;
  ClashMeta | clashmeta | Clash | clash | mihomo | Mihomo) printf 'mihomo' ;;
  V2Ray | v2ray | v2) printf 'v2ray' ;;
  JSON | json) printf 'json' ;;
  *) printf '%s' "$target" ;;
  esac
}
substore_collection() { manager_env_or_setting sub_collection ''; }
substore_links_file() { printf '%s/links.txt' "$(sub_dir)"; }
# 独立上报锁：与 manager 主锁（.lock）分开，避免 watchdog/手动上报并发时
# 两个流程各自拿到主锁的不同阶段、同时 GET→PATCH 造成后写覆盖先写。
# 用 flock 文件锁；无 flock 时 mkdir 锁目录兜底（陈旧锁自愈）。
sub_report_lock_file() { printf '%s/.sub-report.lock' "$(sub_dir)"; }
sub_report_lock_dir() { printf '%s.d' "$(sub_report_lock_file)"; }
sub_report_process_start() {
  local stat
  IFS= read -r stat <"/proc/$1/stat" 2>/dev/null || return 1
  stat="${stat##*) }"
  printf '%s\n' "$stat" | awk '{print $20}'
}
# 必须能证明旧 owner 已死亡/重启/被复用；无法读取元数据时保持锁，绝不靠年龄猜测。
sub_report_owner_dead() {
  local owner="$1" pid started boot extra current_boot current_start
  IFS=' ' read -r pid started boot extra <<<"$owner"
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$started" =~ ^[0-9]+$ && "$boot" =~ ^[a-f0-9-]+$ && -z "$extra" ]] || return 1
  current_boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || return 1
  [ -n "$current_boot" ] || return 1
  [ "$boot" = "$current_boot" ] || return 0
  if [ ! -d "/proc/$pid" ]; then return 0; fi
  current_start="$(sub_report_process_start "$pid")" || return 1
  [ -n "$current_start" ] && [ "$current_start" != "$started" ]
}
sub_report_lock_reclaim() {
  local dir="$1" owner stale
  [ ! -L "$dir" ] && [ -d "$dir" ] && [ -f "$dir/owner" ] && [ ! -L "$dir/owner" ] || return 1
  owner="$(cat -- "$dir/owner" 2>/dev/null)" || return 1
  sub_report_owner_dead "$owner" || return 1
  # 同一锁目录内的回收权只给一个进程；改名后再删除隔离目录，避免删除后来者的活锁。
  mkdir "$dir/reaping" 2>/dev/null || return 1
  if [ "$(cat -- "$dir/owner" 2>/dev/null)" != "$owner" ] || ! sub_report_owner_dead "$owner"; then
    rmdir "$dir/reaping" 2>/dev/null || true; return 1
  fi
  stale="$dir.reaped.${BASHPID}.$RANDOM"
  if [ -e "$stale" ] || ! mv -T -- "$dir" "$stale" 2>/dev/null; then
    rmdir "$dir/reaping" 2>/dev/null || true; return 1
  fi
  rm -rf -- "$stale"
  print_warn '已确认原持有者死亡，回收订阅上报锁。'
}
sub_report_lock_acquire() {
  local start now dir pid started boot owner
  pid="$BASHPID"
  if [ "${SUB_REPORT_LOCK_HELD:-}" = 1 ] && [ "${SUB_REPORT_LOCK_OWNER_PID:-}" = "$pid" ]; then return 0; fi
  start="$(date +%s)"; dir="$(sub_report_lock_dir)"
  if command_exists flock; then
    exec {SUB_REPORT_LOCK_FD}>"$(sub_report_lock_file)" || return 1
    while ! flock -n "${SUB_REPORT_LOCK_FD}" 2>/dev/null; do
      now="$(date +%s)"
      if [ $((now - start)) -ge "${SUB_REPORT_LOCK_TIMEOUT:-60}" ]; then
        eval "exec ${SUB_REPORT_LOCK_FD}>&-" 2>/dev/null || true
        SUB_REPORT_LOCK_FD=""
        print_err '等待订阅上报锁超时（另一上报正在进行）。'; return 1
      fi
      sleep 1
    done
  else
    started="$(sub_report_process_start "$pid")" || { print_err '缺少 flock 且无法核对进程身份。'; return 1; }
    boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || return 1
    [[ "$started" =~ ^[0-9]+$ && "$boot" =~ ^[a-f0-9-]+$ ]] || return 1
    owner="$pid $started $boot"
    while ! mkdir "$dir" 2>/dev/null; do
      if sub_report_lock_reclaim "$dir"; then continue; fi
      now="$(date +%s)"
      if [ $((now - start)) -ge "${SUB_REPORT_LOCK_TIMEOUT:-60}" ]; then
        print_err '等待订阅上报锁超时（活锁或无法确认持有者死亡）。'; return 1
      fi
      sleep 1
    done
    if ! printf '%s\n' "$owner" >"$dir/owner"; then rmdir "$dir" 2>/dev/null || true; return 1; fi
    SUB_REPORT_LOCK_OWNER="$owner"
  fi
  SUB_REPORT_LOCK_OWNER_PID="$pid"
  SUB_REPORT_LOCK_HELD=1
}
sub_report_lock_release() {
  [ "${SUB_REPORT_LOCK_HELD:-}" = 1 ] && [ "${SUB_REPORT_LOCK_OWNER_PID:-}" = "$BASHPID" ] || return 0
  if [ -n "${SUB_REPORT_LOCK_FD:-}" ]; then
    flock -u "${SUB_REPORT_LOCK_FD}" 2>/dev/null || true
    eval "exec ${SUB_REPORT_LOCK_FD}>&-" 2>/dev/null || true
    SUB_REPORT_LOCK_FD=""
  elif [ "$(cat -- "$(sub_report_lock_dir)/owner" 2>/dev/null)" = "${SUB_REPORT_LOCK_OWNER:-}" ]; then
    rm -f -- "$(sub_report_lock_dir)/owner"
    rmdir "$(sub_report_lock_dir)" 2>/dev/null || true
  fi
  SUB_REPORT_LOCK_HELD=0
}
# 旧的全局 last-uploaded.txt 保留但不自动当作所有权证明。不同后端/目标/机器独立记录。
substore_last_uploaded_file() {
  local base machine hash
  if [ -z "${1:-}" ]; then printf '%s/last-uploaded.txt' "$(sub_dir)"; return; fi
  base="$(substore_base)" && machine="$(sub_machine_id)" || return 1
  hash="$(printf '%s\n' "$base" "$(substore_api)" "$1" "$machine" | sub_content_hash /dev/stdin)" || return 1
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s/last-uploaded.%s.txt' "$(sub_dir)" "$hash"
}
# 只在旧缓存目标及成功 hash 均已验证后调用；不覆盖已有的另一份归属记录。
substore_import_legacy_snapshot() (
  local destination previous="$2" hash="$3" temporary
  destination="$(substore_last_uploaded_file "$1")" || return 1
  if [ -e "$destination" ] || [ -L "$destination" ]; then
    sub_route_state_file_safe "$destination" && [ "$(sub_content_hash "$destination")" = "$hash" ]; return
  fi
  temporary="$(mktemp "$(sub_dir)/.last-uploaded.XXXXXX")" || return 1
  trap 'rm -f -- "$temporary"' EXIT
  cp -- "$previous" "$temporary" && chmod 600 "$temporary" || return 1
  [ "$(sub_content_hash "$temporary")" = "$hash" ] || return 1
  if ! ln -- "$temporary" "$destination" 2>/dev/null; then
    sub_route_state_file_safe "$destination" && [ "$(sub_content_hash "$destination")" = "$hash" ] || return 1
  fi
)
substore_shared_name() {
  local name
  name="$(manager_env_or_setting sub_shared_name '')"
  [ -n "$name" ] || name="$(sub_machine)" || return 1
  [ -n "$name" ] || return 1
  printf '%s' "$name"
}

# 严格区分 wrapped/raw、空字符串、缺字段、错误响应；只修改 local 订阅。
sub_remote_content() {
  jq -ers --arg name "${2:-}" '
    if length != 1 then error("multiple JSON values") else .[0] end
    | if type != "object" then error("not an object")
      elif has("status") then
        if .status == "success" and (has("error") | not) and (.data | type) == "object"
        then .data else error("unsuccessful envelope") end
      elif has("data") or has("error") then error("ambiguous object") else . end
    | if .source == "local" and (.name | type) == "string"
        and ($name == "" or .name == $name) and (.content | type) == "string"
      then .content else error("invalid local subscription") end
    | gsub("\r\n"; "\n")
    | if test("[\u0000\r]") then error("invalid control character") else . end
  ' "$1" 2>/dev/null
}
sub_response_error() {
  jq -es --arg code "$2" '
    length == 1 and (.[0] | type == "object" and
      (.status == "error" or .status == "failed") and .error.code == $code)
  ' "$1" >/dev/null 2>&1
}
sub_remote_native_content() {
  jq -ers --arg name "$2" '
    if length != 1 then error("multiple JSON values") else .[0] end
    | if type == "object" and .status == "success" and (has("error") | not) and (.data | type) == "object"
      then .data else error("invalid native envelope") end
    | if .type == "local" and (.id == $name or .name == $name) and (.content | type) == "string"
      then .content else error("invalid local source") end
    | gsub("\r\n"; "\n")
    | if test("[\u0000\r]") then error("invalid control character") else . end
  ' "$1" 2>/dev/null
}
# 判断 GET /api/subs 列表响应里是否存在指定订阅名。
# 返回 0=存在，1=明确不存在，2=无法判断（格式/响应不可解析）。
# Sub-Store 的 getSubscription 在订阅缺失时会因自身 bug 抛 500，
# 因此只在列表能明确判定时才决定新建，避免误覆盖他机订阅。
sub_subscription_exists() {
  local verdict
  verdict="$(jq -rs --arg name "$2" '
    def extract:
      if length != 1 then error("multiple JSON values") else .[0] end
      | if type == "object" and has("status") then
          if .status == "success" and ((.data | type) == "array" or (.data | type) == "object") then .data
          else error("unsuccessful envelope") end
        elif type == "array" or type == "object" then .
        else error("invalid list") end;
    extract
    | if type == "array" then
        (any(.[]; (.name | type) == "string" and .name == $name) | if . then "yes" else "no" end)
      elif type == "object" then (if has($name) then "yes" else "no" end)
      else error("invalid subs collection") end
  ' "$1" 2>/dev/null)" || return 2
  [ "$verdict" = yes ] && return 0
  [ "$verdict" = no ] && return 1
  return 2
}
# 从 GET /api/subs 列表响应中提取指定名称的订阅对象，供 sub_remote_content 严格校验。
sub_sub_from_list() {
  jq -ers --arg name "$2" '
    def unwrap:
      if length != 1 then error("multiple JSON values") else .[0] end
      | if type == "object" and has("status") then
          if .status == "success" and ((.data | type) == "array" or (.data | type) == "object") then .data
          else error("unsuccessful envelope") end
        elif type == "array" or type == "object" then .
        else error("invalid list") end;
    unwrap
    | if type == "array" then map(select((.name | type) == "string" and .name == $name))
      elif type == "object" then (if has($name) then [.[$name]] else [] end)
      else error("invalid subs collection") end
    | if length == 1 then .[0] else error("subscription not unique or missing") end
  ' "$1" >"$3" 2>/dev/null
}
# 默认只输出计数和 SHA256；fragment、错误响应甚至节点名都可能夹带秘密，禁止原样打印。
sub_diagnostic_summary() {
  local label="$1" file="$2" hash count bytes
  [ -f "$file" ] || return 0
  hash="$(sub_content_hash "$file" 2>/dev/null)" || hash=unavailable
  count="$(awk 'length($0) { n++ } END { print n+0 }' "$file")"
  bytes="$(wc -c <"$file" | tr -d '[:space:]')"
  printf '%s: lines=%s bytes=%s sha256=%s\n' "$label" "$count" "$bytes" "$hash" >&2
}
# 限期清理仅限本模块的 debug 目录/旧版诊断文件；不触碰其他订阅状态。
sub_debug_cleanup() {
  local hours dir
  hours="$(manager_env_or_setting sub_debug_retention_hours 24)"
  [[ "$hours" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$hours" -le 168 ] || hours=24
  dir="$(sub_dir)"
  if [ -d "$dir/debug" ] && [ ! -L "$dir/debug" ]; then
    find "$dir/debug" -mindepth 1 -maxdepth 1 -type d -name 'verify.*' -mmin "+$((hours * 60))" -exec rm -rf -- {} + 2>/dev/null || true
  fi
  find "$dir" -mindepth 1 -maxdepth 1 -type f \( -name verify-expected.txt -o -name verify-actual.json \) -mmin "+$((hours * 60))" -delete 2>/dev/null || true
}
sub_debug_capture() (
  local expected="$1" response="$2" dir work
  sub_debug_cleanup
  [ "$(manager_env_or_setting sub_debug_raw 0)" = 1 ] || return 0
  dir="$(sub_dir)/debug"
  [ ! -L "$dir" ] || return 1
  umask 077
  ensure_dir_mode "$dir" 700 || return 1
  work="$(mktemp -d "$dir/verify.XXXXXX")" || return 1
  chmod 700 "$work" || return 1
  if ! cp -- "$expected" "$work/expected.txt" || ! cp -- "$response" "$work/actual.json" ||
      ! chmod 600 "$work/expected.txt" "$work/actual.json"; then
    rm -rf -- "$work"; return 1
  fi
  print_warn "已显式启用 raw 诊断，文件仅保存在本机私有目录：$work（默认保留 24 小时，下次上报时清理）。"
)
print_verify_diff() {
  local response_file="$1" expected_file="$2" name="$3" decoded
  decoded="$(mktemp)" || return 0
  chmod 600 "$decoded" || { rm -f -- "$decoded"; return 0; }
  if sub_remote_content "$response_file" "$name" >"$decoded" 2>/dev/null; then
    print_warn '校验失败：远端内容与期望不一致，脱敏摘要如下：'
    sub_diagnostic_summary remote "$decoded"
  else
    print_warn '校验失败：远端响应无法通过订阅内容解析。'
    sub_diagnostic_summary response "$response_file"
  fi
  sub_diagnostic_summary expected "$expected_file"
  rm -f -- "$decoded"
  return 0
}
# 现有 official/native 客户端没有可证明的跨机 CAS 合同。保留分区写；共享写须显式认领风险。
sub_shared_write_guard() {
  [ "$1" = 1 ] || return 0
  if [ "$(manager_env_or_setting sub_shared_write '')" != best-effort ]; then
    print_err '共享订阅后端未确认 CAS 能力，已拒绝无条件写入；保留现有分组。明确接受竞态时可设置 sub_shared_write=best-effort。'
    return 1
  fi
  print_warn '共享订阅以 best-effort 写入：本地锁/回读不能保证跨机器原子性；仅替换同一目标上次成功上报的精确旧行。'
}
# 验证完整合并结果（含他机行及顺序），不是只检查本机存在。
sub_verify_remote() {
  local decoded result=1
  decoded="$(mktemp)" || return 1
  if sub_remote_content "$1" "${3:-}" >"$decoded"; then
    if jq -en --rawfile actual "$decoded" --rawfile expected "$2" '
      def lines: gsub("\r\n"; "\n") | split("\n") | map(select(length > 0));
      ($actual | lines) == ($expected | lines)
    ' >/dev/null 2>&1; then result=0; fi
  fi
  rm -f "$decoded"
  [ "$result" = 0 ] || print_verify_diff "$1" "$2" "${3:-}"
  return "$result"
}

# 百分号按字节还原 UTF-8，不把 + 当空格、不执行输入。
# 无效编码/控制字符不产生身份，宁可保留旧节点也不能模糊删除第三方。
sub_decode_node_name() {
  local input="$1" output='' char hex
  while [ -n "$input" ]; do
    char="${input:0:1}"; input="${input:1}"
    if [ "$char" = '%' ]; then
      hex="${input:0:2}"
      [[ "$hex" =~ ^[[:xdigit:]]{2}$ ]] || return 1
      [ "$hex" != 00 ] || return 1
      printf -v char '%b' "\x$hex"
      input="${input:2}"
    fi
    [[ "$char" != [[:cntrl:]] ]] || return 1
    output+="$char"
  done
  [ -n "$output" ] || return 1
  printf '%s' "$output"
}
# 仅直连 literal IP+端口作 endpoint 身份；域名永不作 VPS 身份。
# WS/gRPC/XHTTP 等可能共用 CDN IP，保守地仅用完整节点名。
# 保留旧调用方使用的输出全局变量；合并算法不再据此推断所有权。
# shellcheck disable=SC2034
sub_node_identity() {
  local line="$1" rest authority host port query octet part compressed groups
  local -a query_parts ipv6_groups
  SUB_NODE_NAME=''; SUB_NODE_ENDPOINT=''
  [[ "$line" =~ ^(vless|trojan|hysteria2|hy2|tuic|anytls|ss|socks5?):// ]] || return 0
  if [[ "$line" == *'#'* ]]; then
    SUB_NODE_NAME="$(sub_decode_node_name "${line#*#}" 2>/dev/null)" || SUB_NODE_NAME=''
  fi
  rest="${line#*://}"; rest="${rest%%#*}"
  query=''
  [[ "$rest" != *'?'* ]] || query="${rest#*\?}"
  # 编码参数、重复 type 或 plugin/transport 等含糊情况不猜测直连身份。
  [[ "$query" != *'%'* ]] || return 0
  IFS='&' read -r -a query_parts <<<"$query"
  for part in "${query_parts[@]}"; do
    case "$part" in
      type=tcp) ;;
      type=* | host=* | plugin=* | transport=* | network=*) return 0 ;;
    esac
  done
  authority="${rest%%\?*}"; authority="${authority%%/*}"; authority="${authority##*@}"
  if [[ "$authority" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1],,}"; port="${BASH_REMATCH[2]}"
    # 纯十六进制 IPv6；嵌入 IPv4/zone id 保守不匹配，不做 DNS。
    [[ "$host" == *:* && "$host" != *:::* ]] || return 0
    compressed=0
    if [[ "$host" == *::* ]]; then
      compressed=1; part="${host#*::}"
      [[ "$part" != *::* ]] || return 0
    else
      [[ "$host" != :* && "$host" != *: ]] || return 0
    fi
    IFS=: read -r -a ipv6_groups <<<"$host"
    groups=0
    for part in "${ipv6_groups[@]}"; do
      [ -n "$part" ] || continue
      [ "${#part}" -le 4 ] || return 0
      groups=$((groups + 1))
    done
    if [ "$compressed" = 1 ]; then [ "$groups" -lt 8 ] || return 0
    else [ "$groups" = 8 ] || return 0; fi
  elif [[ "$authority" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
    local -a octets
    IFS=. read -r -a octets <<<"$host"
    for octet in "${octets[@]}"; do
      [ "${#octet}" -le 3 ] && [ "$((10#$octet))" -le 255 ] || return 0
    done
  else return 0; fi
  [ "${#port}" -le 5 ] && [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ] || return 0
  SUB_NODE_ENDPOINT="$host:$((10#$port))"
}
sub_merge_lines() {
  # $1 remote, $2 local snapshot, $3 previous successful local snapshot.
  local line
  local -A previous=() new_lines=()
  [ -r "$1" ] && [ -r "$2" ] || return 1
  if [ -e "$3" ]; then
    [ -r "$3" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"; [ -n "$line" ] || continue
      previous["$line"]=1
    done <"$3"
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"; [ -n "$line" ] || continue
    new_lines["$line"]=1
  done <"$2"
  [ "${#new_lines[@]}" -gt 0 ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"; [ -n "$line" ] || continue
    [ -z "${previous[$line]:-}" ] && [ -z "${new_lines[$line]:-}" ] || continue
    # 同名、CDN、相同 IP:port 都不是所有权证明。只移除该目标已成功上报过的精确行。
    printf '%s\n' "$line"
  done <"$1"
  # 本机去重后追加在末尾；他机重复行也原样保留。
  awk 'length($0) { sub(/\r$/, ""); if (length($0) && !seen[$0]++) print }' "$2"
}
# 每次 HTTP 尝试上限 1..600 秒，连接上限 1..120 秒；拒绝小数/符号/前导零和溢出。
# GET 保留两次重试；整个上报可包含多次读取，不以此作为任务总时限。
sub_load_http_timeouts() {
  local key value limit default
  for key in sub_request_timeout sub_connect_timeout; do
    if [ "$key" = sub_request_timeout ]; then limit=600; default=120
    else limit=120; default=20; fi
    # manager 的 env_var 会修剪输入，先严格校验显式原始环境值。
    value="${!key:-}"
    if [ -n "$value" ] && ! [[ "$value" =~ ^[1-9][0-9]{0,2}$ ]]; then
      print_err "$key 必须是 1..$limit 的整数秒。"; return 1
    fi
    value="$(manager_env_or_setting "$key" '' && printf '.')" || return 1
    value="${value%.}"
    if [ -n "$value" ]; then
      if ! [[ "$value" =~ ^[1-9][0-9]{0,2}$ ]] || [ "$value" -gt "$limit" ]; then
        print_err "$key 必须是 1..$limit 的整数秒。"; return 1
      fi
    fi
    if [ "$key" = sub_request_timeout ]; then
      SUB_REQUEST_TIMEOUT_EXPLICIT="$value"; SUB_REQUEST_TIMEOUT="${value:-$default}"
    else
      SUB_CONNECT_TIMEOUT_EXPLICIT="$value"; SUB_CONNECT_TIMEOUT="${value:-$default}"
    fi
  done
}
sub_http() {
  # 不自动重试写请求：无条件重复 PATCH 可能覆盖其他 VPS 的并发更新。
  local method="$1" url="$2" header="$3" response="$4"
  local -a args=(-sS --connect-timeout "${SUB_CONNECT_TIMEOUT:-20}" --max-time "${SUB_REQUEST_TIMEOUT:-120}" -o "$response" -w '%{http_code}' -H "@$header")
  if [ "$method" = GET ]; then args+=(--retry 2 --retry-delay 2)
  else args+=(-X "$method" --data-binary "@$5"); fi
  curl "${args[@]}" "$url" 2>/dev/null
}
# curl 28 仅回读完整结果以确认提交；不重发 POST/PATCH，其他传输错误仍失败。
sub_http_write() {
  local method="$1" url="$2" read_url="$3" header="$4" response="$5" payload="$6" merged="$7" name="$8"
  local status rc=0 attempt
  status="$(sub_http "$method" "$url" "$header" "$response" "$payload")" || rc=$?
  if [ "$rc" = 28 ]; then
    for attempt in 1 2; do
      status="$(sub_http GET "$read_url" "$header" "$response")" || status=000
      if [ "$status" = 200 ] && sub_verify_remote "$response" "$merged" "$name"; then
        printf '200'; return 0
      fi
    done
    return 28
  fi
  [ "$rc" = 0 ] || return "$rc"
  printf '%s' "$status"
}
sub_write_payload() {
  jq -n --arg name "$1" --rawfile content "$2" '{name:$name,source:"local",content:$content}' >"$3"
}
# POST 撞键后重新读取、严格解析、重新合并；绝不 PATCH 旧 merged。
sub_dedup_retry() {
  local name="$1" header="$2" response="$3" merged="$4" local_file="$5" previous="$6" remote="$7" payload="$8"
  local base status
  base="$(substore_base)" || return 1
  status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$header" "$response")" || return 1
  [ "$status" = 200 ] && sub_remote_content "$response" "$name" >"$remote" || return 1
  sub_merge_lines "$remote" "$local_file" "$previous" >"$merged" || return 1
  sub_write_payload "$name" "$merged" "$payload" || return 1
  status="$(sub_http_write PATCH "$base/api/sub/$(url_encode "$name")" "$base/api/sub/$(url_encode "$name")" "$header" "$response" "$payload" "$merged" "$name")" || return 1
  [ "$status" = 200 ] && sub_remote_content "$response" "$name" >/dev/null || return 1
  printf '%s' "$status"
}
# 子 shell 隔离清理 trap；失败不得写成功状态/hash。
sub_report_substore_upload() (
  local name="$1" shared="$2" base token file work status method hash url attempt previous verified=0
  base="$(substore_base)" || { print_err 'Sub-Store 地址无效；需要 HTTPS，HTTP loopback 须显式 sub_allow_http_loopback=1。'; return 1; }
  sub_shared_write_guard "$shared" || return 1
  sub_debug_cleanup
  previous="$(substore_last_uploaded_file "$name")" || { print_err '无法确定订阅稳定机器 ID。'; return 1; }
  command_exists curl && command_exists jq || { print_err 'Sub-Store 上报需要 curl 和 jq。'; return 1; }
  sub_load_http_timeouts || return 1
  file="$(substore_links_file)"
  [ -s "$file" ] || { print_err '节点链接文件不存在或为空。'; return 1; }
  work="$(mktemp -d "$(sub_dir)/.report.XXXXXX")" || return 1
  trap 'rm -rf -- "$work"' EXIT
  umask 077
  cp -- "$file" "$work/local" || return 1
  token="$(substore_token)"
  {
    printf 'Content-Type: application/json\n'
    if [ -n "$token" ]; then printf 'Authorization: Bearer %s\n' "$token"; fi
  } >"$work/header"
  status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$work/header" "$work/response")" || status=000
  method=PATCH
  if [ "$status" = 200 ]; then
    sub_remote_content "$work/response" "$name" >"$work/remote" || {
      print_err '远端订阅 schema 非法或非 local，放弃写入以保护其他节点。'; return 1;
    }
  elif [ "$status" = 404 ] && {
    sub_response_error "$work/response" SUBSCRIPTION_NOT_FOUND || sub_response_error "$work/response" RESOURCE_NOT_FOUND;
  }; then
    method=POST; : >"$work/remote"
  elif [ "$status" = 500 ] || [ "$status" = 502 ] || [ "$status" = 503 ] || [ "$status" = 504 ]; then
    # Sub-Store 某些版本在订阅缺失时会抛 500（getSubscription 自身 delete bug），
    # 单靠错误码无法区分“不存在”和“读取失败”。用 GET /api/subs 列表二次判定：
    # 明确不存在 → POST 新建；明确存在 → 从列表取 content 作为合并基线；不可判定 → 放弃写入。
    local list_status list_rc=2
    list_status="$(sub_http GET "$base/api/subs" "$work/header" "$work/list")" || list_status=000
    if [ "$list_status" = 200 ]; then
      sub_subscription_exists "$work/list" "$name" && list_rc=0 || list_rc=$?
      if [ "$list_rc" = 0 ]; then
        if ! sub_sub_from_list "$work/list" "$name" "$work/listsub" ||
           ! sub_remote_content "$work/listsub" "$name" >"$work/remote"; then
          print_err '订阅已存在但列表内容不可用，放弃写入以保护其他节点。'; return 1
        fi
        print_warn "单订阅读取失败（HTTP $status），已从订阅列表获取合并基线。"
      elif [ "$list_rc" = 1 ]; then
        method=POST; : >"$work/remote"
        print_warn "单订阅读取失败（HTTP $status），列表确认不存在，改为新建。"
      else
        print_err "读取远端订阅失败（HTTP $status，列表不可判定），放弃写入。"; return 1
      fi
    else
      print_err "读取远端订阅失败（HTTP $status，列表 HTTP $list_status），放弃写入。"; return 1
    fi
  else
    print_err "读取远端订阅失败（HTTP $status），放弃写入。"; return 1
  fi
  sub_merge_lines "$work/remote" "$work/local" "$previous" >"$work/merged" || {
    print_err '合并订阅失败，放弃写入。'; return 1;
  }
  sub_write_payload "$name" "$work/merged" "$work/payload" || return 1
  url="$base/api/sub/$(url_encode "$name")"
  [ "$method" != POST ] || url="$base/api/subs"
  status="$(sub_http_write "$method" "$url" "$base/api/sub/$(url_encode "$name")" "$work/header" "$work/response" "$work/payload" "$work/merged" "$name")" || status=000
  if [ "$status" != 000 ] && [ "$method" = POST ] && sub_response_error "$work/response" DUPLICATE_KEY; then
    print_warn '订阅已存在，重新读取并合并后 PATCH。'
    status="$(sub_dedup_retry "$name" "$work/header" "$work/response" "$work/merged" \
      "$work/local" "$previous" "$work/remote" "$work/payload")" || {
      print_err '重复创建后的重读/合并/更新失败。'; return 1;
    }
  fi
  if { [ "$status" != 200 ] && [ "$status" != 201 ]; } ||
      ! sub_remote_content "$work/response" "$name" >/dev/null; then
    print_err "Sub-Store 写入失败（HTTP $status 或响应 schema 错误）。"; return 1
  fi
  for attempt in 1 2 3; do
    # 带 no-cache 头绕过面板/CDN 的 GET 缓存，读到 PATCH 后的最新内容
    printf "Cache-Control: no-cache\nPragma: no-cache\n" >"$work/verify-header"
    cat "$work/header" >>"$work/verify-header"
    status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$work/verify-header" "$work/response")" || status=000
    if [ "$status" = 200 ] && sub_verify_remote "$work/response" "$work/merged" "$name"; then
      verified=1; break
    fi
    if [ "$attempt" -lt 3 ]; then sleep 1; fi
  done
  if [ "$verified" != 1 ]; then
    sub_debug_capture "$work/merged" "$work/response" || true
    print_err "完整合并结果校验失败（最后一次 GET HTTP ${status:-000}；可能并发冲突或 CDN 缓存）；未记录成功或 hash。"
    return 1
  fi
  hash="$(sub_content_hash "$work/local")" || return 1
  [ -n "$hash" ] || return 1
  official_target="$(substore_official_target)"
  if [ -n "$official_target" ]; then
    url="$base/download/$(url_encode "$name")?target=$(url_encode "$official_target")"
  else
    url="$base/download/$(url_encode "$name")"
  fi
  cp -- "$work/local" "$previous" || return 1
  chmod 600 "$previous" || return 1
  printf '%s\n' "$url" >"$(sub_url_file)" || return 1
  chmod 600 "$(sub_url_file)" || return 1
  set_setting sub_url "$url" && set_setting sub_hash "$hash" && set_setting sub_links_hash "$hash" || return 1
  if [ "$shared" = 1 ]; then set_setting sub_shared 1 || return 1
  else set_setting sub_machine "$name" || return 1; fi
  [ -z "$SUB_REQUEST_TIMEOUT_EXPLICIT" ] || set_setting sub_request_timeout "$SUB_REQUEST_TIMEOUT_EXPLICIT" || return 1
  [ -z "$SUB_CONNECT_TIMEOUT_EXPLICIT" ] || set_setting sub_connect_timeout "$SUB_CONNECT_TIMEOUT_EXPLICIT" || return 1
  print_ok "节点已上报 Sub-Store（完整合并校验通过）：$url"
)
substore_native_target() {
  # 不要在这里再嵌套调用 substore_target：测试/受限 shell 的嵌套命令替换
  # 可能丢失函数定义。直接读环境变量或 settings 文件。
  local target="${sub_target:-}"
  if [ -z "$target" ] && [ -r "${SETTING_FILE:-}" ]; then
    target="$(jq -r '.sub_target // empty' "${SETTING_FILE}" 2>/dev/null | tr -d '\r')" || target=""
  fi
  [ -n "$target" ] || target='SingBox'
  case "$target" in
  SingBox | sing-box | singbox) printf 'sing-box' ;;
  ClashMeta | clashmeta | Clash | clash | mihomo) printf 'mihomo' ;;
  JSON | json) printf 'json' ;;
  *) printf '%s' "$target" ;;
  esac
}

# Cloudflare-native Sub-Store（https://github.com/realchendahuang/sub-store-cloudflare）：
# 它的 local source API 是 /api/sources/:name，下载链接由 /api/link/source/:name 生成，
# 不存在官方 Sub-Store 的 /api/sub/:name 与 /download/:name?target=。
sub_report_substore_native_upload() (
  local name="$1" shared="$2" base token file work status method hash url attempt previous verified=0
  base="$(substore_base)" || { print_err 'Sub-Store 地址无效；需要 HTTPS，HTTP loopback 须显式 sub_allow_http_loopback=1。'; return 1; }
  sub_shared_write_guard "$shared" || return 1
  sub_debug_cleanup
  previous="$(substore_last_uploaded_file "$name")" || { print_err '无法确定订阅稳定机器 ID。'; return 1; }
  command_exists curl && command_exists jq || { print_err 'Sub-Store 上报需要 curl 和 jq。'; return 1; }
  sub_load_http_timeouts || return 1
  file="$(substore_links_file)"
  [ -s "$file" ] || { print_err '节点链接文件不存在或为空。'; return 1; }
  work="$(mktemp -d "$(sub_dir)/.report.XXXXXX")" || return 1
  trap 'rm -rf -- "$work"' EXIT
  umask 077
  cp -- "$file" "$work/local" || return 1
  token="$(substore_token)"
  {
    printf 'Content-Type: application/json\n'
    if [ -n "$token" ]; then printf 'Authorization: Bearer %s\n' "$token"; fi
  } >"$work/header"
  status="$(sub_http GET "$base/api/sources/$(url_encode "$name")" "$work/header" "$work/response")" || status=000
  method=PATCH
  if [ "$status" = 200 ]; then
    sub_remote_native_content "$work/response" "$name" >"$work/remote" || {
      print_err '远端 source schema 非法，放弃写入以保护其他节点。'; return 1;
    }
  elif [ "$status" = 404 ]; then
    method=POST
    : >"$work/remote"
  else
    print_err "读取 Sub-Store source 失败（HTTP $status），放弃写入。"; return 1
  fi
  sub_merge_lines "$work/remote" "$work/local" "$previous" >"$work/merged" || {
    print_err '合并订阅失败，放弃写入。'; return 1;
  }
  if [ "$method" = POST ]; then
    jq -n --arg name "$name" --rawfile content "$work/merged" \
      '{id:$name,name:$name,type:"local",content:$content,enabled:true,filters:[],meta:{}}' >"$work/payload" || return 1
    status="$(sub_http POST "$base/api/sources" "$work/header" "$work/response" "$work/payload")" || status=000
  else
    jq -n --rawfile content "$work/merged" '{content:$content}' >"$work/payload" || return 1
    status="$(sub_http PATCH "$base/api/sources/$(url_encode "$name")" "$work/header" "$work/response" "$work/payload")" || status=000
  fi
  if [ "$status" = 409 ] && [ "$method" = POST ]; then
    # 并发创建撞键：重新读取基线、合并后改 PATCH，绝不直接覆盖旧内容。
    status="$(sub_http GET "$base/api/sources/$(url_encode "$name")" "$work/header" "$work/response")" || status=000
    [ "$status" = 200 ] || { print_err 'source 已存在但读取失败，放弃写入。'; return 1; }
    sub_remote_native_content "$work/response" "$name" >"$work/remote" || return 1
    sub_merge_lines "$work/remote" "$work/local" "$previous" >"$work/merged" || return 1
    jq -n --rawfile content "$work/merged" '{content:$content}' >"$work/payload" || return 1
    status="$(sub_http PATCH "$base/api/sources/$(url_encode "$name")" "$work/header" "$work/response" "$work/payload")" || status=000
  fi
  if [ "$status" != 200 ] && [ "$status" != 201 ]; then
    print_err "Sub-Store source 写入失败（HTTP $status）。"; return 1
  fi
  for attempt in 1 2 3; do
    printf "Cache-Control: no-cache\nPragma: no-cache\n" >"$work/verify-header"
    cat "$work/header" >>"$work/verify-header"
    status="$(sub_http GET "$base/api/sources/$(url_encode "$name")" "$work/verify-header" "$work/response")" || status=000
    if [ "$status" = 200 ] &&
       sub_remote_native_content "$work/response" "$name" >"$work/actual"; then
      # API 可能保留/丢失尾换行；按文本内容比较，避免把等价内容误判为失败。
      if [ "$(cat "$work/merged")" = "$(cat "$work/actual")" ]; then
        verified=1; break
      fi
    fi
    [ "$attempt" -ge 3 ] || sleep 1
  done
  if [ "$verified" != 1 ]; then
    sub_diagnostic_summary expected "$work/merged"
    sub_diagnostic_summary response "$work/response"
    sub_debug_capture "$work/merged" "$work/response" || true
    print_err "完整合并结果校验失败（最后一次 GET HTTP ${status:-000}）；未记录成功或 hash，请重试。"
    return 1
  fi
  hash="$(sub_content_hash "$work/local")" || return 1
  [ -n "$hash" ] || return 1
  status="$(sub_http GET "$base/api/link/source/$(url_encode "$name")?target=$(url_encode "$(substore_native_target)")" "$work/header" "$work/response")" || status=000
  url="$(jq -er 'select(.status == "success") | .data.url | select(type == "string")' "$work/response" 2>/dev/null)" || {
    print_err "生成 Sub-Store 下载链接失败（HTTP $status）。"; return 1;
  }
  if [ "$status" != 200 ] || [[ "$url" == *[[:space:][:cntrl:]]* ]] ||
      ! sub_validate_base_url "${url%%\?*}" >/dev/null; then
    print_err 'Sub-Store 返回的下载链接无效或不安全。'; return 1
  fi
  cp -- "$work/local" "$previous" || return 1
  chmod 600 "$previous" || return 1
  printf '%s\n' "$url" >"$(sub_url_file)" || return 1
  chmod 600 "$(sub_url_file)" || return 1
  set_setting sub_url "$url" && set_setting sub_hash "$hash" && set_setting sub_links_hash "$hash" || return 1
  if [ "$shared" = 1 ]; then set_setting sub_shared 1 || return 1
  else set_setting sub_machine "$name" || return 1; fi
  [ -z "$SUB_REQUEST_TIMEOUT_EXPLICIT" ] || set_setting sub_request_timeout "$SUB_REQUEST_TIMEOUT_EXPLICIT" || return 1
  [ -z "$SUB_CONNECT_TIMEOUT_EXPLICIT" ] || set_setting sub_connect_timeout "$SUB_CONNECT_TIMEOUT_EXPLICIT" || return 1
  print_ok "节点已上报 Sub-Store（Cloudflare native，完整合并校验通过）：$url"
)

sub_report_substore_shared() {
  local name
  name="$(substore_shared_name)" || return 1
  sub_report_substore_upload "$name" 1
}
sub_report_substore() (
  sub_machine_preflight || return $?
  sub_report_lock_acquire || return 1
  trap 'sub_report_lock_release' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  local rc=0 name shared=0
  if [ "$(manager_env_or_setting sub_shared '')" = 1 ]; then
    shared=1; name="$(substore_shared_name)" || return 1
  else name="$(sub_machine)" || return 1; fi
  if [ "$(substore_api)" = cloudflare ] || [ "$(substore_api)" = native ]; then
    sub_report_substore_native_upload "$name" "$shared" || rc=$?
  else sub_report_substore_upload "$name" "$shared" || rc=$?; fi
  return "$rc"
)
