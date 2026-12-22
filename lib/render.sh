#!/usr/bin/env bash
set -eEuo pipefail

umask 077

rollback_new_node() {
  local tag="$1"
  local cert_file="${2:-}"
  local key_file="${3:-}"
  delete_node_records "$tag" || true
  remove_node_certificates "$tag" "$cert_file" "$key_file"
  render_config || true
  start_service || true
}

save_node_bundle() {
  local tag="$1"
  local node_json="$2"
  local secret_json="$3"
  json_set_record "${NODES_FILE}" "$tag" "$node_json"
  json_set_record "${SECRETS_FILE}" "$tag" "$secret_json"
  invalidate_port_caches
}

# DNS values use the same schema and environment > persisted > default priority.
# Invalid input fails the render; it must never disable DNS or select defaults.
render_dns_object() {
  local __dns_servers __servers __strategy
  __dns_servers="$(manager_env_or_setting "dns_servers")" || return 1
  case "${__dns_servers,,}" in
  off | none | 0 | false | disabled) printf '{}'; return 0 ;;
  esac
  if ! __servers="$(settings_dns_servers_json "$__dns_servers" 2>/dev/null)"; then
    print_err "dns_servers URL 无效，已拒绝渲染；现有 DNS 配置保留。"
    return 1
  fi
  case "$(manager_env_or_setting "ip_version" "4")" in
  6 | v6) __strategy="prefer_ipv6" ;;
  *) __strategy="prefer_ipv4" ;;
  esac
  jq -n --argjson servers "$__servers" --arg strategy "$__strategy" '{dns: {
    servers: (($servers | .[0].tag = "primary") + [{type: "udp", tag: "bootstrap", server: "8.8.8.8"}]),
    final: "primary",
    disable_cache: false,
    cache_capacity: 4096,
    strategy: $strategy
  }}'
}

# 1.2：可观测面开关。clash_api 仅监听 127.0.0.1（无暴露风险），secret 随机生成持久化。
clash_api_enabled() {
  case "$(manager_env_or_setting "clash_api" "")" in
  0 | off | no | false) return 1 ;;
  *) return 0 ;;
  esac
}

# 端口占用进程名（root 下 ss -p 可取）；取不到或无占用返回空串。
# BUG-09：UDP 端口（TUIC/HY2）也必须能识别——旧实现固定用 ss -tlnpH，
# 只覆盖 TCP，对 UDP 端口恒返回空，doctor 的"占用者"提示对 UDP 协议全部失灵。
port_owner_name() {
  local port="$1" proto="${2:-any}" dump line name pid real
  command_exists ss || {
    printf ''
    return 0
  }
  case "${proto}" in
  tcp) dump="$(ss -ltnpH 2>/dev/null || true)" ;;
  udp) dump="$(ss -lunpH 2>/dev/null || true)" ;;
  *) dump="$(ss -ltunpH 2>/dev/null || true)" ;;
  esac
  # 不依赖列号：ss 带 netid（-tu）与不带（-t）时列数不同，按"末字段以 :PORT 结尾"
  # 定位行再抽进程名，避免 $4/$5 取错列导致恒空（历史 bug）。
  line="$(printf '%s\n' "${dump}" | awk -v p=":${port}" '{ for (i = 1; i <= NF; i++) if ($i ~ (p "$")) { print; next } }' | head -n 1)"
  [ -n "${line}" ] || {
    printf ''
    return 0
  }
  name="$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<<"${line}" | head -n 1)"
  # Alpine gcompat：sing-box 经 ld-linux/ld-musl 启动时 comm 显示为加载器名
  # （如 ld-musl-aarch64），直接比对 "sing-box" 会失败并把自身误判成“其他进程占用”。
  # 仅在这种加载器名下，用 ss 给出的 pid 读 cmdline 还原真实程序名。
  case "${name}" in
  ld-linux* | ld-musl*)
    pid="$(sed -n 's/.*pid=\([1-9][0-9]*\).*/\1/p' <<<"${line}" | head -n 1)"
    if [[ "${pid}" =~ ^[1-9][0-9]*$ ]] && [ -r "/proc/${pid}/cmdline" ]; then
      real="$(tr '\0' '\n' <"/proc/${pid}/cmdline" 2>/dev/null | awk '
        NR == 1 { prev = $0; next }
        prev == "--argv0" || prev == "--" { n = split($0, p, "/"); print p[n]; exit }
        { prev = $0 }
      ')"
      [ -n "${real}" ] && name="${real}"
    fi
    ;;
  esac
  printf '%s' "${name}"
}

# 挑一个空闲的 clash api 端口：默认 19990，被占时在 20000-39999 随机试 20 次
pick_free_clash_port() {
  local p n=0
  if ! system_has_port "19990" && ! metadata_has_port "19990"; then
    printf '19990'
    return 0
  fi
  while [ "${n}" -lt 20 ]; do
    p=$(( (RANDOM * 32768 + RANDOM) % 20000 + 20000 ))
    if ! system_has_port "${p}" && ! metadata_has_port "${p}"; then
      printf '%s' "${p}"
      return 0
    fi
    n=$((n + 1))
  done
  printf '19990'
}

# BUG-09：只读路径（status/list/连接摘要）不得写 settings。旧实现里
# clash_api_port 在只读场景也可能 set_setting 改端口，导致"看一眼状态"就
# 改动持久化配置。clash_api_port_readonly 只解析不落盘。
clash_api_port_readonly() {
  clash_api_port_resolve 0
}

clash_api_port() {
  clash_api_port_resolve 1
}

clash_api_port_resolve() {
  local persist="${1:-1}"
  local p owner explicit running_ctl running_port
  # rep 流程里本机 sing-box 刚被停止、端口刚释放，进程级端口缓存已过期，必须重取
  invalidate_port_caches
  # 运行中的 sing-box 实际监听的 controller 端口是最高优先级事实：
  # 本函数还会被 status/连接摘要等只读路径调用（无渲染），此时绝不能与运行实例漂移，
  # 也不能在只读路径里顺手改写 settings（否则 config/settings/runtime 三方不一致）
  running_ctl="$(jq -r '.experimental.clash_api.external_controller // empty' "${CONFIG_FILE}" 2>/dev/null || true)"
  running_port="${running_ctl##*:}"
  if [ -n "${running_port}" ] && [[ "${running_port}" =~ ^[0-9]+$ ]] && system_has_port "${running_port}" \
    && [ "$(port_owner_name "${running_port}")" = "sing-box" ]; then
    printf '%s' "${running_port}"
    return 0
  fi
  explicit="$(env_var "clash_api_port")"
  # 显式指定的环境变量优先且完全尊重用户输入（占用冲突只提示不擅改）
  if [ -z "${explicit}" ]; then
    p="$(get_setting "clash_api_port")"
  else
    p="${explicit}"
  fi
  if [ -n "${p}" ]; then
    if ! [[ "${p}" =~ ^[0-9]+$ ]] || [ "${p}" -lt 1 ] || [ "${p}" -gt 65535 ]; then
      p="19990"
    fi
    if system_has_port "${p}"; then
      owner="$(port_owner_name "${p}")"
      if [ "${owner}" = "sing-box" ]; then
        printf '%s' "${p}"
        return 0
      fi
      if [ -n "${explicit}" ]; then
        print_warn "clash api 端口 ${p}（clash_api_port 显式指定）被 ${owner:-其他进程} 占用，sing-box 可能启动失败。"
        printf '%s' "${p}"
        return 0
      fi
      # 历史持久化端口被其他服务抢占（实测：mm/mihomo 的 clash api 同样默认 19990，
      # 同机共存会让 sing-box 因 external controller 绑定失败无限重启）——自动换口并重新持久化
      local picked
      picked="$(pick_free_clash_port)"
      [ "${persist}" = "1" ] && set_setting "clash_api_port" "${picked}" || true
      print_warn "clash api 端口 ${p} 被 ${owner:-其他进程} 占用，已自动改用 ${picked}。"
      printf '%s' "${picked}"
      return 0
    fi
    printf '%s' "${p}"
    return 0
  fi
  # 从未配置：默认 19990；被占时自动换口并持久化，避免同机 mihomo/mm 冲突导致启动失败
  local picked
  picked="$(pick_free_clash_port)"
  [ "${persist}" = "1" ] && set_setting "clash_api_port" "${picked}" || true
  if [ "${picked}" != "19990" ]; then
    print_warn "默认 clash api 端口 19990 已被占用，clash api 自动改用 ${picked}。"
  fi
  printf '%s' "${picked}"
}

ensure_clash_api_secret() {
  local s
  s="$(get_setting "clash_api_secret")"
  if [ -z "${s}" ]; then
    s="$(generate_hex 16)"
    set_setting "clash_api_secret" "${s}"
  fi
  printf '%s' "${s}"
}

# 1.1/1.2：experimental 段——cache_file 连接缓存（重启秒级恢复）+ clash_api 可观测。
# 生成整段 JSON（{} 表示该节留空），供 render_config 合并。
render_experimental_object() {
  local __cache_path
  mkdir -p "${RUNTIME_DIR}" 2>/dev/null || true
  __cache_path="${RUNTIME_DIR}/core/cache.db"
  if clash_api_enabled; then
    jq -n \
      --arg cache_path "${__cache_path}" \
      --arg controller "127.0.0.1:$(clash_api_port)" \
      --arg secret "$(ensure_clash_api_secret)" '{
        experimental: {
          cache_file: { enabled: true, path: $cache_path },
          clash_api: { external_controller: $controller, secret: $secret }
        }
      }'
  else
    jq -n --arg cache_path "${__cache_path}" '{
      experimental: { cache_file: { enabled: true, path: $cache_path } }
    }'
  fi
}

# 1.2：clash_api 基础 curl。controller 或 secret 缺失/curl 不可用时返回失败。
clash_api_fetch() {
  local _p="$1" _out
  command_exists curl || return 1
  _out="$(curl -fsS --max-time 4 -H "Authorization: Bearer $(ensure_clash_api_secret)" \
    "http://127.0.0.1:$(clash_api_port_readonly)${_p}" 2>/dev/null || true)"
  [ -n "${_out}" ] || return 1
  printf '%s' "${_out}"
}

# 1.2：活跃连接汇总行（数量 + 上下行速率），供 sbm status 展示。
clash_api_conn_summary() {
  local _out _active _down _up _start _elapsed
  clash_api_enabled || return 1
  _out="$(clash_api_fetch "/connections" 2>/dev/null || true)"
  [ -n "${_out}" ] || {
    print_warn "clash_api 不可达（sing-box 可能未运行或未启用实验面）。"
    return 1
  }
  _active="$(printf '%s' "${_out}" | jq -r '.connections | length // 0' 2>/dev/null || printf 0)"
  _down="$(printf '%s' "${_out}" | jq -r '.downloadTotal // empty' 2>/dev/null || true)"
  _up="$(printf '%s' "${_out}" | jq -r '.uploadTotal // empty' 2>/dev/null || true)"
  _start="$(printf '%s' "${_out}" | jq -r '.startTime // empty' 2>/dev/null || true)"
  # 速率 = 累计字节 ×8 / 运行秒数（downloadTotal/uploadTotal 为字节）
  if [[ "${_down}" =~ ^[0-9]+$ ]] && [[ "${_up}" =~ ^[0-9]+$ ]] && [[ "${_start}" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    _elapsed=$(( $(date +%s) - ${_start%.*} ))
    (( _elapsed < 0 )) && _elapsed=0
    printf '%s 连接 | 下行 %s | 上行 %s' \
      "${_active}" \
      "$(_fmt_mbps "${_down}" "${_elapsed}")" \
      "$(_fmt_mbps "${_up}" "${_elapsed}")"
  else
    printf '%s 连接' "${_active}"
  fi
}

# 1.2：watchdog 探活失败时把当前 connections dump 到运行时日志辅助根因定位。
clash_api_dump_connections() {
  [ -f "${NODES_FILE}" ] || return 0
  clash_api_enabled || return 0
  command_exists curl || return 0
  local _out
  _out="$(clash_api_fetch "/connections" 2>/dev/null || true)"
  [ -n "${_out}" ] || return 0
  {
    printf '\n[%s] clash_api connections dump（探活失败快照）：\n' "$(date -Is 2>/dev/null || date +%s)"
    printf '%s\n' "${_out}" | jq '{downloadTotal, uploadTotal, connections: [(.connections|length)]}' 2>/dev/null || printf '%s\n' "${_out}"
  } >>"${RUNTIME_DIR}/clash-api-dump.log" 2>/dev/null || true
}

# 字节→Mbps：bytes ×8 / 秒 / 1e6 = bytes / 秒 / 125000
_fmt_mbps() {
  local _b="$1" _s="$2" _mbps=0
  [ "${_s}" -gt 0 ] 2>/dev/null && _mbps=$((_b / _s / 125000))
  printf '%s Mbps' "${_mbps}"
}

render_quic_windows() {
  if [ -n "${__render_quic_windows:-}" ]; then
    printf '%s\n' "$__render_quic_windows"
    return 0
  fi
  local memory
  memory="$(effective_memory_kb)" || return 1
  [[ "$memory" =~ ^[0-9]+$ ]] || memory=131072
  if [ "$memory" -ge 1048576 ]; then
    printf '33554432 67108864\n'
  elif [ "$memory" -ge 524288 ]; then
    printf '16777216 67108864\n'
  elif [ "$memory" -ge 262144 ]; then
    printf '8388608 33554432\n'
  else
    printf '4194304 8388608\n'
  fi
}

render_config() {
  # The first QUIC node fills this render's capacity/policy cache. TCP-only
  # renders do no memory probing; later nodes reuse values without subshells.
  local __render_capacity_cache=1 __render_quic_stream='' __render_quic_conn='' __render_tuic_zero_rtt=''
  local tmp dns_object experimental_object __tfo __tka_iv record
  dns_object="$(render_dns_object)" || return 1
  migrate_custom_certificates || return 1
  # Resolve global TCP options once for this render, never across render calls.
  case "$(manager_env_or_setting "tcp_fast_open" "")" in
  "" | 1) __tfo=true ;;
  *) __tfo=false ;;
  esac
  __tka_iv="$(manager_env_or_setting "tcp_keep_alive_interval" "")"
  [[ "${__tka_iv}" =~ ^[0-9]+(ms|[smh])$ ]] || __tka_iv="30s"
  tmp="$(mktemp "${BASE_DIR}/.config.XXXXXX")" || return 1
  # 数据面日志等级可调（warn/info/debug），生产默认 warn 降低高负载磁盘 IO
  local log_level
  log_level="$(manager_env_or_setting "log_level" "")"
  if [ "$(manager_env_or_setting "debug_flag" "0")" = "1" ]; then
    log_level="debug"
  fi
  case "${log_level}" in
  "info" | "debug") : ;;
  *) log_level="warn" ;;
  esac
  if ! experimental_object="$(render_experimental_object)"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! node_meta_records | while IFS= read -r record; do
    render_inbound_for_tag "${record%%$'\x1f'*}" "$__tfo" "$__tka_iv" "$record" || return 1
  done | jq -s --arg log_path "${BASE_DIR}/logs/sing-box.log" --arg log_level "${log_level}" --argjson dns_object "${dns_object}" --argjson experimental "${experimental_object}" '{
    log: {
      level: $log_level,
      timestamp: true,
      output: $log_path
    },
    inbounds: .,
    outbounds: [
      { type: "direct", tag: "direct" }
    ],
    route: ({
      final: "direct",
      auto_detect_interface: true
    } + (if ($dns_object | has("dns")) then { default_domain_resolver: { server: $dns_object.dns.final } } else {} end))
  } + $dns_object + $experimental' >"${tmp}"; then
    rm -f "${tmp}"
    print_err "写入 sing-box 配置失败。"
    return 1
  fi
  # S4：落盘前用 sing-box 校验 tmp，失败则删除 tmp、保留旧配置并报错（fail-closed）
  if [ -n "${SINGBOX_BIN:-}" ] && [ -x "${SINGBOX_BIN}" ]; then
    local check_out=""
    if ! check_out="$(run_bounded "${SINGBOX_BIN}" check -c "${tmp}" 2>&1)"; then
      rm -f "${tmp}"
      print_err "sing-box check 失败，已拒绝覆盖现有配置（旧配置保留）。"
      if [ -n "${check_out}" ]; then
        printf '%s\n' "${check_out}" | tail -n 5 | while IFS= read -r line; do
          print_err "  ${line}"
        done
      fi
      return 1
    fi
  fi
  if ! settings_persist_environment dns_servers bbr_profile tuic_zero_rtt; then
    rm -f "${tmp}"
    return 1
  fi
  if ! chmod 600 "${tmp}" || ! mv "${tmp}" "${CONFIG_FILE}"; then
    rm -f "${tmp}"
    print_err "保存 sing-box 配置失败。"
    return 1
  fi
}

node_meta_records() {
  jq -nr --arg requested "${1:-}" --arg order "${2:-sorted}" \
    --slurpfile records "${NODES_FILE}" --slurpfile credentials "${SECRETS_FILE}" '
    def state: if length == 1 and (.[0] | type) == "object" then .[0] else error("invalid state file") end;
    ($records | state) as $nodes |
    ($credentials | state) as $secrets |
    (if $requested != "" then $requested elif $order == "stored" then $nodes | keys_unsorted[] else $nodes | keys[] end) as $tag |
    ($nodes[$tag] // {}) as $n |
    ($secrets[$tag] // {}) as $s |
    [
      $tag,
      ($n.protocol // ""),
      ($n.name // ""),
      (($n.port // "") | tostring),
      ($s.uuid // ""),
      ($s.password // ""),
      ($s.private_key // ""),
      ($n.public_key // ""),
      ($n.short_id // ""),
      ($n.reality_server // ""),
      ($n.tls_server // ""),
      ($n.preferred_domain // ""),
      ($n.host_domain // ""),
      ($n.ws_path // ""),
      ($n.ws_mode // ""),
      (($n.cdn_port // "") | tostring),
      ($n.cdn_sni // ""),
      ($n.certificate_mode // ""),
      ($n.certificate_path // ""),
      ($n.key_path // ""),
      ($n.endpoint_domain // ""),
      ($n.argo_mode // ""),
      ($s.argo_token // ""),
      (($n.up_mbps // "") | tostring),
      (($n.down_mbps // "") | tostring),
      ($n.username // ""),
      ($n.snell_version // 6)
    ] | map(tostring) | if any(.[]; test("[\\x00\\r\\n\\x1f]")) then error("invalid metadata delimiter") else join("\u001f") end
  '
}

node_meta() {
  local -a NODE_META
  node_meta_array "$1" || return 1
  printf '%s\n' "${NODE_META[@]:0:25}"
}

node_meta_array() {
  local tag="$1" record="${2:-}"
  if [ -z "$record" ]; then record="$(node_meta_records "$tag")" || return 1; fi
  [ "${record%%$'\x1f'*}" = "$tag" ] || return 1
  IFS=$'\x1f' read -r -a NODE_META <<<"${record#*$'\x1f'}"
  [ "${#NODE_META[@]}" -eq 26 ]
}

render_inbound_for_tag() {
  local tag="$1"
  local protocol name port uuid password username cert_file key_file ws_path reality_server tls_server
  local up_mbps down_mbps __bbr_profile private_key short_id snell_version __zero_rtt __quic_stream __quic_conn
  local __tfo="${2:-}" __tka_iv="${3:-}"

  node_meta_array "$tag" "${4:-}" || return 1
  protocol="${NODE_META[0]}"
  name="${NODE_META[1]}"
  port="${NODE_META[2]}"
  uuid="${NODE_META[3]}"
  password="${NODE_META[4]}"
  private_key="${NODE_META[5]}"
  short_id="${NODE_META[7]}"
  reality_server="${NODE_META[8]}"
  tls_server="${NODE_META[9]}"
  ws_path="${NODE_META[12]}"
  cert_file="${NODE_META[17]}"
  key_file="${NODE_META[18]}"
  up_mbps="${NODE_META[22]}"
  down_mbps="${NODE_META[23]}"
  username="${NODE_META[24]}"
  # Optional normalized values belong to one render_config call. Direct callers
  # still resolve each omitted option from the current environment/settings.
  if [ "$#" -lt 2 ]; then
    case "$(manager_env_or_setting "tcp_fast_open" "")" in
    "" | 1) __tfo=true ;;
    *) __tfo=false ;;
    esac
  fi
  if [ "$#" -lt 3 ]; then
    __tka_iv="$(manager_env_or_setting "tcp_keep_alive_interval" "")"
    [[ "${__tka_iv}" =~ ^[0-9]+(ms|[smh])$ ]] || __tka_iv="30s"
  fi

  case "$protocol" in
  vless-reality)
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg uuid "$uuid" \
      --arg server "$reality_server" \
      --arg private_key "$private_key" \
      --arg short_id "$short_id" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" '{
          type: "vless",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          tcp_fast_open: $tfo,
          tcp_keep_alive: $tka_iv,
          users: [{ name: $name, uuid: $uuid, flow: "xtls-rprx-vision" }],
          tls: {
            enabled: true,
            server_name: $server,
            reality: {
              enabled: true,
              handshake: { server: $server, server_port: 443 },
              private_key: $private_key,
              short_id: ($short_id | split(",") | map(select(. != "")))
            }
          }
        }'
    ;;
  vless-ws-tls)
    # 主 inbound：TLS 端口（v1.2.4 起 CDN 模式统一单端口：客户端连 CDN 边缘，CF 按 SSL 模式
    # Full/Full(Strict) 以 HTTPS 回源到本 TLS 端口，无需明文回源 inbound）。
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg uuid "$uuid" \
      --arg ws_path "$ws_path" \
      --arg cert_file "$cert_file" \
      --arg key_file "$key_file" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" '{
          type: "vless",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          tcp_fast_open: $tfo,
          tcp_keep_alive: $tka_iv,
          users: [{ name: $name, uuid: $uuid }],
          tls: {
            enabled: true,
            certificate_path: $cert_file,
            key_path: $key_file
          },
          transport: { type: "ws", path: $ws_path, max_early_data: 2048, early_data_header_name: "Sec-WebSocket-Protocol" }
        }'
    ;;
  snell)
    snell_version="${NODE_META[25]:-6}"
    # Snell 走 TCP/QUIC：snell inbound 复用 listen 选项，补齐 TFO/keepalive，
    # 与分享链接声明（tfo=true）和其余 TCP inbound 保持一致，减少握手 RTT。
    jq -n \
      --arg tag "$tag" \
      --arg password "$password" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" \
      --argjson version "$snell_version" '{
        type: "snell",
        tag: $tag,
        listen: "::",
        listen_port: $port,
        tcp_fast_open: $tfo,
        tcp_keep_alive: $tka_iv,
        version: $version,
        psk: $password
      }'
    ;;
  vless-xudp)
    # 旧版 VLESS+XUDP 兼容渲染；新建节点使用 Snell。
    # 由客户端 packet_encoding=xudp 启用，服务端不需要 multiplex。
    # 不加 flow：优先保证 XUDP 的客户端兼容性。
    if [ -n "$reality_server" ] && [ -n "$private_key" ]; then
      jq -n \
        --arg tag "$tag" \
        --arg name "$name" \
        --arg uuid "$uuid" \
        --arg server "$reality_server" \
        --arg private_key "$private_key" \
        --arg short_id "$short_id" \
        --argjson port "$port" \
        --argjson tfo "${__tfo}" \
        --arg tka_iv "${__tka_iv}" '{
            type: "vless",
            tag: $tag,
            listen: "::",
            listen_port: $port,
            tcp_fast_open: $tfo,
            tcp_keep_alive: $tka_iv,
            users: [{ name: $name, uuid: $uuid }],
            tls: {
              enabled: true,
              server_name: $server,
              reality: {
                enabled: true,
                handshake: { server: $server, server_port: 443 },
                private_key: $private_key,
                short_id: ($short_id | split(",") | map(select(. != "")))
              }
            }
          }'
    else
      jq -n \
        --arg tag "$tag" \
        --arg name "$name" \
        --arg uuid "$uuid" \
        --arg cert_file "$cert_file" \
        --arg key_file "$key_file" \
        --arg server "$tls_server" \
        --argjson port "$port" \
        --argjson tfo "${__tfo}" \
        --arg tka_iv "${__tka_iv}" '{
            type: "vless",
            tag: $tag,
            listen: "::",
            listen_port: $port,
            tcp_fast_open: $tfo,
            tcp_keep_alive: $tka_iv,
            users: [{ name: $name, uuid: $uuid }],
            tls: {
              enabled: true,
              server_name: $server,
              certificate_path: $cert_file,
              key_path: $key_file
            }
          }'
    fi
    ;;
  anytls)
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg password "$password" \
      --arg cert_file "$cert_file" \
      --arg key_file "$key_file" \
      --arg server "$tls_server" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" '{
          type: "anytls",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          tcp_fast_open: $tfo,
          tcp_keep_alive: $tka_iv,
          users: [{ name: $name, password: $password }],
          tls: {
            enabled: true,
            server_name: $server,
            certificate_path: $cert_file,
            key_path: $key_file
          }
        }'
    ;;
  vless-argo)
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg uuid "$uuid" \
      --arg ws_path "$ws_path" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" '{
          type: "vless",
          tag: $tag,
          listen: "127.0.0.1",
          listen_port: $port,
          tcp_fast_open: $tfo,
          tcp_keep_alive: $tka_iv,
          users: [{ name: $name, uuid: $uuid }],
          transport: { type: "ws", path: $ws_path, max_early_data: 2048, early_data_header_name: "Sec-WebSocket-Protocol" }
        }'
    ;;
  tuic-v5)
    if [ -n "${__render_tuic_zero_rtt:-}" ]; then
      __zero_rtt="$__render_tuic_zero_rtt"
    else
      case "$(manager_env_or_setting "tuic_zero_rtt" "1")" in
      0 | off | false | no) __zero_rtt=false ;;
      *) __zero_rtt=true ;;
      esac
      [ "${__render_capacity_cache:-0}" != 1 ] || __render_tuic_zero_rtt="$__zero_rtt"
    fi
    if [ -n "${__render_quic_stream:-}" ] && [ -n "${__render_quic_conn:-}" ]; then
      __quic_stream="$__render_quic_stream"; __quic_conn="$__render_quic_conn"
    else
      read -r __quic_stream __quic_conn <<<"$(render_quic_windows)"
      if [ "${__render_capacity_cache:-0}" = 1 ]; then
        __render_quic_stream="$__quic_stream"; __render_quic_conn="$__quic_conn"
      fi
    fi
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg uuid "$uuid" \
      --arg password "$password" \
      --arg cert_file "$cert_file" \
      --arg key_file "$key_file" \
      --argjson zero_rtt "$__zero_rtt" \
      --argjson stream_window "$__quic_stream" \
      --argjson conn_window "$__quic_conn" \
      --argjson port "$port" '{
          type: "tuic",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [{ name: $name, uuid: $uuid, password: $password }],
          congestion_control: "bbr",
          zero_rtt_handshake: $zero_rtt,
          stream_receive_window: $stream_window,
          connection_receive_window: $conn_window,
          tls: {
            enabled: true,
            alpn: ["h3"],
            certificate_path: $cert_file,
            key_path: $key_file
          }
        }'
    ;;
  hy2)
    up_mbps="${up_mbps:-0}"
    down_mbps="${down_mbps:-0}"
    # 全局 bbr_profile：aggressive|standard|conservative（sing-box 1.14.0+），空=默认
    __bbr_profile="$(manager_env_or_setting "bbr_profile")" || return 1
    settings_validate_value bbr_profile "$__bbr_profile" || return 1
    if [ -n "${__render_quic_stream:-}" ] && [ -n "${__render_quic_conn:-}" ]; then
      __quic_stream="$__render_quic_stream"; __quic_conn="$__render_quic_conn"
    else
      read -r __quic_stream __quic_conn <<<"$(render_quic_windows)"
      if [ "${__render_capacity_cache:-0}" = 1 ]; then
        __render_quic_stream="$__quic_stream"; __render_quic_conn="$__quic_conn"
      fi
    fi
    # 未设置带宽时使用核心的自适应 BBR；仅显式值启用固定带宽模式。
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg password "$password" \
      --arg cert_file "$cert_file" \
      --arg key_file "$key_file" \
      --argjson up_mbps "${up_mbps:-0}" \
      --argjson down_mbps "${down_mbps:-0}" \
      --arg bbr_profile "${__bbr_profile}" \
      --argjson stream_window "$__quic_stream" \
      --argjson conn_window "$__quic_conn" \
      --argjson port "$port" '{
          type: "hysteria2",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          users: [{ name: $name, password: $password }],
          stream_receive_window: $stream_window,
          connection_receive_window: $conn_window,
          tls: {
            enabled: true,
            alpn: ["h3"],
            certificate_path: $cert_file,
            key_path: $key_file
          }
        }
        + (if ($up_mbps > 0) then { up_mbps: $up_mbps } else {} end)
        + (if ($down_mbps > 0) then { down_mbps: $down_mbps } else {} end)
        + (if ($bbr_profile != "") then { bbr_profile: $bbr_profile } else {} end)'
    ;;
  socks5)
    jq -n \
      --arg tag "$tag" \
      --arg username "$username" \
      --arg password "$password" \
      --argjson port "$port" \
      --argjson tfo "${__tfo}" \
      --arg tka_iv "${__tka_iv}" '{
          type: "socks",
          tag: $tag,
          listen: "::",
          listen_port: $port,
          tcp_fast_open: $tfo,
          tcp_keep_alive: $tka_iv,
          users: [{ username: $username, password: $password }]
        }'
    ;;
  *)
    print_err "不支持的节点协议：${protocol}"
    return 1
    ;;
  esac
}
