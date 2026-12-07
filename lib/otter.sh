#!/usr/bin/env bash
# Otter Proxy 侧车节点（https://github.com/virgo699/otter-proxy）
#
# otter 是自研协议：sing-box / mihomo / xray 都无法作为客户端连接它，所以
# 不能像 tuic/hy2 那样写进入站配置。这里的做法是把上游 otter-server 作为
# 独立侧车进程托管：每个 otter 节点一个配置目录、一份自签证书、一个 token、
# 一个 otter:// 链接，链路生命周期跟随管理器（start/stop/restart/卸载）。
#
# 链接由邀请信息生成，只能被 otter-client 导入；主流客户端不认，因此不会
# 出现在 Clash/sing-box 订阅里（订阅生成会跳过 otter 节点）。

OTTER_VERSION="0.2.7"
OTTER_RELEASE_BASE="${OTTER_RELEASE_BASE:-https://github.com/virgo699/otter-proxy/releases/download/v${OTTER_VERSION}}"
# 自建静态二进制（musl，无 glibc 依赖）：官方 Release 只有 glibc>=2.34 构建，
# Debian 10/11、CentOS、Alpine 等机器跑不起来。这里优先用我们的静态构建。
OTTER_STATIC_BASE="${OTTER_STATIC_BASE:-https://github.com/famintt/Singbox-Manager/releases/download/otter-static-${OTTER_VERSION}}"
OTTER_STATIC_SHA256_X86_64='712a48b5850cb649c266beba29062f896e2a11589ce635db81ebe65afee4e2dd'
OTTER_STATIC_SHA256_AARCH64='5e2450b01505574ba14b6ff5f64c3080c2118d1351cd14561a8eb35b64d152ef'
OTTER_DEFAULT_SNI="${OTTER_DEFAULT_SNI:-www.apple.com}"

otter_root_dir() {
  printf '%s\n' "${BASE_DIR}/otter"
}

otter_bin_dir() {
  printf '%s\n' "$(otter_root_dir)/bin"
}

otter_server_bin() {
  printf '%s\n' "$(otter_bin_dir)/otter-server"
}

otter_node_dir() {
  local tag="$1"
  printf '%s/%s\n' "$(otter_root_dir)" "$tag"
}

otter_node_file() {
  local tag="$1" name="$2"
  printf '%s/%s\n' "$(otter_node_dir "$tag")" "$name"
}

otter_unit_name() { printf 'singbox-manager-otter-%s\n' "$1"; }

otter_service_unit() {
  printf '/etc/systemd/system/%s.service\n' "$(otter_unit_name "$1")"
}

# Legacy unit names were shared by managers. Recognize only the exact command
# belonging to this installation before stopping, migrating or deleting one.
otter_unit_owned() {
  local file="$1" tag="$2"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  grep -Fxq "ExecStart=$(otter_server_bin) run --config $(otter_node_file "$tag" server.toml)" "$file"
}

otter_legacy_service_unit() {
  local file="/etc/systemd/system/otter-$1.service"
  otter_unit_owned "$file" "$1" || return 1
  printf '%s\n' "$file"
}

otter_asset_name() {
  case "$(uname -m 2>/dev/null)" in
  x86_64 | amd64) printf 'otter-proxy-linux-x86_64.tar.gz\n' ;;
  aarch64 | arm64) printf 'otter-proxy-linux-aarch64.tar.gz\n' ;;
  *) return 1 ;;
  esac
}

otter_binary_ready() {
  local bin actual expected version source archive digest extra receipt
  bin="$(otter_server_bin)"
  [ -f "$bin" ] && [ ! -L "$bin" ] && [ -x "$bin" ] || return 1
  # Process fixtures may use their own minimal executable. Production never
  # accepts an executable merely because its mode or .static marker exists.
  if [ "${SBM_TEST_MODE:-0}" = 1 ] && [ "${SBM_TEST_OTTER_BINARY_BYPASS:-0}" = 1 ]; then return 0; fi
  actual="$(sha256sum "$bin" 2>/dev/null | awk '{print $1}')" || return 1
  expected="$(otter_static_sha256)" || return 1
  [ "$actual" != "$expected" ] || return 0
  # A checked upstream archive records its current version and installed file
  # digest. The record survives the one-command explicit digest environment.
  receipt="${bin}.verified-${actual}"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  read -r version source archive digest extra <"$receipt" || return 1
  [ "$version" = "$OTTER_VERSION" ] && [ -z "$extra" ] || return 1
  [[ "$archive" =~ ^[a-f0-9]{64}$ && "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  case "$source" in
  upstream)
    expected="$(otter_upstream_sha256)" || return 1
    [ "$archive" = "$expected" ] || return 1 ;;
  custom)
    # Explicitly pinned custom archives have their executable version checked
    # at install time. Retain that identity after a one-command override ends.
    if [ -n "${OTTER_UPSTREAM_SHA256:-}" ]; then
      expected="$(otter_upstream_sha256)" || return 1
      [ "$archive" = "$expected" ] || return 1
    fi ;;
  *) return 1 ;;
  esac
  [ "$actual" = "$digest" ]
}

# 下载并安装 otter-server：优先使用带固定摘要的静态构建；
# 静态构建不可用时仅回退固定版本、固定摘要的官方构建。
otter_static_asset() {
  case "$(uname -m)" in
  x86_64 | amd64) printf '%s\n' "otter-server-linux-x86_64-musl" ;;
  aarch64 | arm64) printf '%s\n' "otter-server-linux-aarch64-musl" ;;
  *) return 1 ;;
  esac
}

otter_static_sha256() {
  local arch fallback
  case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64; fallback="$OTTER_STATIC_SHA256_X86_64" ;;
  aarch64 | arm64) arch=aarch64; fallback="$OTTER_STATIC_SHA256_AARCH64" ;;
  *) return 1 ;;
  esac
  if declare -p OTTER_STATIC_SHA256 >/dev/null 2>&1; then printf '%s\n' "${OTTER_STATIC_SHA256[$arch]:-$fallback}"
  else printf '%s\n' "$fallback"; fi
}

otter_upstream_sha256() {
  local expected="${OTTER_UPSTREAM_SHA256:-}" arch
  if [ -z "$expected" ]; then
    case "$(uname -m)" in x86_64 | amd64) arch=x86_64 ;; aarch64 | arm64) arch=aarch64 ;; *) return 1 ;; esac
    if declare -p OTTER_UPSTREAM_ARCHIVE_SHA256 >/dev/null 2>&1; then
      expected="${OTTER_UPSTREAM_ARCHIVE_SHA256[$arch]:-}"
    else
      case "$arch" in
      x86_64) expected=cde6e8c8ca49e40fe47c357482007398eb79231dd393e3ba814cc94821790617 ;;
      aarch64) expected=cb6b0c8bfa0e750e809e303631aa01a7957864e4235954802eaf23bf3bd9b9ed ;;
      esac
    fi
  fi
  [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  printf '%s\n' "${expected,,}"
}

otter_install_static_binary() {
  local asset expected bin_dir bin tmp actual candidate
  asset="$(otter_static_asset)" || return 1
  expected="$(otter_static_sha256)" || return 1
  command -v curl >/dev/null 2>&1 || return 1
  bin_dir="$(otter_bin_dir)"
  bin="$(otter_server_bin)"
  mkdir -p "$bin_dir" || return 1
  tmp="$(mktemp -d)" || return 1
  print_info "下载 otter-server 静态构建（${asset}）..."
  if ! curl -fsSL --connect-timeout 15 --max-time 300 -o "$tmp/$asset" "${OTTER_STATIC_BASE}/${asset}"; then
    rm -rf "$tmp"
    print_warn "静态构建下载失败。"
    return 1
  fi
  actual="$(sha256sum "$tmp/$asset" 2>/dev/null | awk '{ print $1 }')"
  if [ "$actual" != "$expected" ]; then
    rm -rf "$tmp"
    print_warn "静态构建校验失败（期望 $expected，实际 $actual）。"
    return 1
  fi
  candidate="$(mktemp "${bin}.candidate.XXXXXX")" || { rm -rf "$tmp"; return 1; }
  if ! install -m 0755 "$tmp/$asset" "$candidate" ||
    [ "$(sha256sum "$candidate" | awk '{print $1}')" != "$expected" ] ||
    ! mv -f -- "$candidate" "$bin"; then
    rm -f -- "$candidate"
    rm -rf "$tmp"
    print_warn "静态构建安装失败，原二进制已保留。"
    return 1
  fi
  : >"${bin}.static"
  rm -f -- "${bin}.verified" "${bin}".verified-*
  rm -rf "$tmp"
  print_ok "otter-server 已安装（静态）：$bin"
}

otter_install_binary() {
  local asset bin_dir bin tmp expected actual candidate digest verified source=upstream version_output
  if otter_binary_ready; then
    return 0
  fi
  if otter_install_static_binary; then
    return 0
  fi
  # Static failure may only fall back to the pinned v0.2.7 archive digest.
  if ! expected="$(otter_upstream_sha256)"; then
    print_err "otter-server 上游构建缺少有效固定摘要，已中止。"
    return 1
  fi
  if ! asset="$(otter_asset_name)"; then
    print_err "otter 不支持当前架构：$(uname -m 2>/dev/null)"
    return 1
  fi
  if ! command -v curl >/dev/null 2>&1; then
    print_err "otter 需要 curl 下载二进制。"
    return 1
  fi
  bin_dir="$(otter_bin_dir)"
  bin="$(otter_server_bin)"
  mkdir -p "$bin_dir" || return 1
  tmp="$(mktemp -d)" || return 1

  print_info "下载 otter-server（${asset}，官方构建，摘要已显式固定）..."
  if ! curl -fsSL --connect-timeout 15 --max-time 300 \
    -o "$tmp/$asset" "${OTTER_RELEASE_BASE}/${asset}"; then
    rm -rf "$tmp"
    print_err "otter-server 下载失败：${OTTER_RELEASE_BASE}/${asset}"
    return 1
  fi
  actual="$(sha256sum "$tmp/$asset" 2>/dev/null | awk '{ print $1 }')"
  if [ "$actual" != "$expected" ]; then
    rm -rf "$tmp"
    print_err "otter-server 校验失败：期望 $expected，实际 ${actual:-<空>}"
    return 1
  fi
  candidate="$(mktemp "${bin}.candidate.XXXXXX")" || { rm -rf "$tmp"; return 1; }
  # Stream only the expected executable; never extract archive paths or links.
  if ! tar -xOzf "$tmp/$asset" "${asset%.tar.gz}/otter-server" >"$candidate" 2>/dev/null ||
    [ ! -s "$candidate" ] || ! chmod 0755 "$candidate"; then
    rm -f -- "$candidate"
    rm -rf "$tmp"
    print_err "otter-server 安装失败。"
    return 1
  fi
  # 候选文件先校验可执行，再原子替换，避免半截二进制覆盖可用版本。
  if ! "$candidate" --help >/dev/null 2>&1 && ! "$candidate" --version >/dev/null 2>&1; then
    rm -f -- "$candidate"
    rm -rf "$tmp"
    print_err "otter-server 候选不可执行，已放弃替换。"
    return 1
  fi
  if [ -n "${OTTER_UPSTREAM_SHA256:-}" ]; then
    source=custom
    version_output="$("$candidate" --version 2>/dev/null)" || version_output=""
    if [ "$version_output" != "otter-server $OTTER_VERSION" ]; then
      rm -f -- "$candidate"; rm -rf "$tmp"
      print_err "自定义 otter-server 必须报告固定版本 $OTTER_VERSION。"
      return 1
    fi
  fi
  digest="$(sha256sum "$candidate" | awk '{print $1}')" || { rm -f -- "$candidate"; rm -rf "$tmp"; return 1; }
  verified="$(mktemp "${bin}.verified.XXXXXX")" || { rm -f -- "$candidate"; rm -rf "$tmp"; return 1; }
  printf '%s %s %s %s\n' "$OTTER_VERSION" "$source" "$expected" "$digest" >"$verified" || { rm -f -- "$candidate" "$verified"; rm -rf "$tmp"; return 1; }
  chmod 600 "$verified" || { rm -f -- "$candidate" "$verified"; rm -rf "$tmp"; return 1; }
  # Publish the digest-addressed record before the binary. If either rename
  # fails, the old binary and its identity record remain usable.
  if ! mv -f -- "$verified" "${bin}.verified-${digest}" || ! mv -f -- "$candidate" "$bin"; then
    rm -f -- "$candidate" "$verified"
    rm -rf "$tmp"
    print_err "otter-server 替换失败。"
    return 1
  fi
  rm -rf "$tmp"
  chmod 0755 "$bin" 2>/dev/null || true
  rm -f "${bin}.static"
  print_ok "otter-server 已安装：$bin"
}

otter_new_token() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16 2>/dev/null && return 0
  fi
  od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n' && return 0
  return 1
}

# 生成 otter 用的自签证书：必须是终端实体证书（CA:FALSE + serverAuth），
# 否则 rustls 客户端报 CaUsedAsEndEntity 直接握手失败。
# 证书与私钥都存 DER：上游用面向字节的方式读取 cert_file/key_file。
otter_generate_cert() {
  local dir="$1" sni="$2" cfg
  if [ -z "$sni" ]; then
    sni="$OTTER_DEFAULT_SNI"
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    print_err "otter 需要 openssl 生成证书。"
    return 1
  fi
  # 不能直接用 `openssl req -x509 -addext ...`：Debian/Ubuntu 的 req 配置默认带
  # x509_extensions = v3_ca，会在证书里再塞一条 basicConstraints=CA:TRUE，与我们的
  # CA:FALSE 重复，rustls 直接拒绝（ExtensionValueInvalid）。这里用独立配置只输出一次。
  cfg="$dir/openssl.cnf"
  cat >"$cfg" <<EOF
[req]
distinguished_name = req_dn
prompt = no
x509_extensions = req_ext
[req_dn]
CN = ${sni}
[req_ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${sni}
EOF
  if ! openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" -config "$cfg" >/dev/null 2>&1; then
    rm -f "$cfg"
    print_err "otter 证书生成失败。"
    return 1
  fi
  rm -f "$cfg"
  openssl x509 -in "$dir/cert.pem" -outform DER -out "$dir/server.crt" 2>/dev/null || return 1
  openssl pkcs8 -topk8 -nocrypt -in "$dir/key.pem" -outform DER -out "$dir/server.key" 2>/dev/null || return 1
  chmod 600 "$dir/server.key" "$dir/key.pem" 2>/dev/null || true
  rm -f "$dir/key.pem"
  return 0
}

otter_write_invitation() {
  local dir="$1" advertise="$2" sni="$3" token="$4" quic="$5" display_name="${6:-}"
  local cert_b64 quic_json tmp
  if [ -n "$display_name" ] && ! jq -ne --arg name "$display_name" '$name | test("\\S")' >/dev/null; then
    print_err "Otter 节点名称不能只包含空白。"
    return 1
  fi
  cert_b64="$(base64 -w0 <"$dir/server.crt" 2>/dev/null || base64 <"$dir/server.crt" | tr -d '\n')" || return 1
  quic_json="true"
  if [ "$quic" = "0" ]; then
    quic_json="false"
  fi
  tmp="$(mktemp "$dir/invitation.json.XXXXXX")" || return 1
  if ! jq -nc \
      --arg name "$display_name" \
      --arg server "$advertise" \
      --arg server_name "$sni" \
      --arg token "$token" \
      --arg certificate "$cert_b64" \
      --argjson enable_quic "$quic_json" \
      '{server:$server,server_name:$server_name,token:$token,certificate:$certificate,enable_quic:$enable_quic}
       + (if $name == "" then {} else {name:$name} end)' >"$tmp"; then
      rm -f "$tmp"
      return 1
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dir/invitation.json" || { rm -f "$tmp"; return 1; }
  return 0
}

# otter://<base64url(无填充) invitation.json>#<URL-encoded display name>
otter_link_from_invitation() {
  local dir="$1" sni="$2" display_name="${3:-}" payload fragment
  payload="$(base64 -w0 <"$dir/invitation.json" 2>/dev/null || base64 <"$dir/invitation.json" | tr -d '\n')" || return 1
  payload="$(printf '%s' "$payload" | tr '+/' '-_' | tr -d '=')"
  if [ -z "$display_name" ]; then
    display_name="$(jq -r --arg fallback "$sni" 'if (.name // "") != "" then .name else $fallback end' "$dir/invitation.json")" || return 1
  fi
  fragment="$(jq -nr --arg name "$display_name" '$name | @uri')" || return 1
  printf 'otter://%s#%s\n' "$payload" "$fragment"
}

otter_resolve_quic_window() {
  local requested="${1:-}" memory_kb
  if [ -z "$requested" ]; then requested="$(manager_env_or_setting ot_quic_window auto)" || return 1; fi
  case "$requested" in
  '' | auto)
    if declare -F effective_memory_kb >/dev/null 2>&1; then
      memory_kb="$(effective_memory_kb)" || memory_kb=''
    else
      memory_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)" || memory_kb=''
    fi
    if [[ "$memory_kb" =~ ^[1-9][0-9]*$ ]] && [ "$memory_kb" -ge 524288 ]; then printf 'high\n'
    else printf 'default\n'; fi
    ;;
  default | high) printf '%s\n' "$requested" ;;
  *) print_err "ot_quic_window 无效：应为 auto、default 或 high。"; return 1 ;;
  esac
}

otter_write_server_toml() {
  local dir="$1" port="$2" token="$3" quic="$4" profile stream_window receive_window send_window tmp strings
  local -a quoted=()
  profile="$(otter_resolve_quic_window "${5:-}")" || return 1
  case "$profile" in
  high) stream_window=16777216; receive_window=67108864; send_window=33554432 ;;
  default) stream_window=8388608; receive_window=33554432; send_window=16777216 ;;
  *) return 1 ;;
  esac
  # JSON string escaping is also valid for TOML basic strings. This covers
  # custom tokens and installation paths containing quotes or backslashes.
  strings="$(jq -nr --arg token "$token" --arg dir "$dir" '$token, ($dir + "/server.crt"), ($dir + "/server.key") | tojson')" || return 1
  mapfile -t quoted <<<"$strings"
  tmp="$(mktemp "$dir/server.toml.XXXXXX")" || return 1
  {
    printf 'listen_tcp = "0.0.0.0:%s"\n' "$port"
    if [ "$quic" = "0" ]; then
      printf 'listen_quic = ""\n'
      printf 'enable_quic = false\n'
    else
      printf 'listen_quic = "0.0.0.0:%s"\n' "$port"
      printf 'enable_quic = true\n'
    fi
    printf 'token = %s\n' "${quoted[0]}"
    printf 'cert_file = %s\n' "${quoted[1]}"
    printf 'key_file = %s\n' "${quoted[2]}"
    printf 'quic_stream_receive_window_bytes = %s\n' "$stream_window"
    printf 'quic_receive_window_bytes = %s\n' "$receive_window"
    printf 'quic_send_window_bytes = %s\n' "$send_window"
  } >"$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" && mv -f -- "$tmp" "$dir/server.toml" || { rm -f -- "$tmp"; return 1; }
  return 0
}

otter_proc_matches() {
  local pid="$1" config
  local -a proc_argv=()
  config="$(otter_node_file "$2" server.toml)"
  managed_proc_exe "$pid" "$(otter_server_bin)" || return 1
  managed_proc_argv "$pid" || return 1
  [ "${#proc_argv[@]}" = 4 ] && [ "${proc_argv[1]}" = run ] &&
    [ "${proc_argv[2]}" = --config ] && [ "${proc_argv[3]}" = "$config" ]
}

otter_node_identity() {
  local tag="$1" unit pid birth file
  unit="$(otter_service_unit "$tag")"
  if [ -f "$unit" ] && systemd_available; then
    otter_unit_owned "$unit" "$tag" || return 1
    pid="$(systemctl show -p MainPID --value "$(otter_unit_name "$tag").service" 2>/dev/null)" || return 1
    if [ "$pid" != 0 ]; then
      birth="$(managed_proc_birth "$pid")" && otter_proc_matches "$pid" "$tag" || return 1
      printf '%s %s\n' "$pid" "$birth"; return
    fi
  fi
  file="$(otter_node_file "$tag" pid)"
  if managed_pid_read "$file" otter_proc_matches "$tag"; then return; fi
  # Older releases sometimes recorded a shell PID. Adopt only our exact binary
  # and node configuration, including processes launched by a legacy unit.
  for file in /proc/[0-9]*/cmdline; do
    pid="${file#/proc/}"; pid="${pid%/cmdline}"
    otter_proc_matches "$pid" "$tag" 2>/dev/null || continue
    birth="$(managed_proc_birth "$pid")" || continue
    printf '%s %s\n' "$pid" "$birth"; return 0
  done
  return 1
}

otter_node_running() { otter_node_identity "$1" >/dev/null; }

otter_node_ready() {
  local tag="$1" port
  otter_node_running "$tag" || return 1
  port="$(node_value "$tag" port)" || return 1
  probe_tcp_port 127.0.0.1 "$port" 1 || return 1
  if [ "$(node_value "$tag" otter_quic)" != 0 ]; then udp_port_binding_alive "$port" || return 1; fi
}

otter_start_node() {
  local tag="$1" dir bin port unit pidfile
  dir="$(otter_node_dir "$tag")"
  port="$(node_value "$tag" port 2>/dev/null || true)"
  if [ ! -f "$dir/server.toml" ] || [ -z "$port" ]; then
    print_err "otter 节点缺少配置或端口：$tag"
    return 1
  fi
  # Revalidate existing installations before adopting a running process or
  # restarting it; stale/tampered executables must go through a verified update.
  if ! otter_binary_ready && ! otter_install_binary; then return 1; fi
  # Disable only this installation's old unit before publishing its namespaced unit.
  local legacy
  if systemd_available && legacy="$(otter_legacy_service_unit "$tag")"; then
    systemctl disable --now "${legacy##*/}" >/dev/null 2>&1 || return 1
    rm -f -- "$legacy" || return 1
    systemctl daemon-reload >/dev/null 2>&1 || return 1
  fi
  if otter_node_running "$tag"; then
    otter_node_ready "$tag"
    return $?
  fi
  bin="$(otter_server_bin)"
  local compat_env="" env_line=""
  if [ ! -f "${bin}.static" ] && otter_compat_required; then
    if ! otter_ensure_gcompat; then
      print_err "musl 系统需要 gcompat（glibc 兼容层）才能运行 otter，自动安装失败。"
      return 1
    fi
    if ! otter_ensure_compat_lib; then
      return 1
    fi
    compat_env="LD_PRELOAD=$(otter_compat_lib)"
    env_line="Environment=${compat_env}
"
  fi
  if systemd_available; then
    local tmp_unit
    unit="$(otter_service_unit "$tag")"
    [ ! -e "$unit" ] || otter_unit_owned "$unit" "$tag" || return 1
    tmp_unit="$(mktemp "${unit}.XXXXXX")" || return 1
    cat >"$tmp_unit" <<EOF
[Unit]
Description=Otter Proxy Server (${tag})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ReadWritePaths=${dir}
WorkingDirectory=${dir}
${env_line}ExecStart=${bin} run --config ${dir}/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    if ! chmod 0644 "$tmp_unit" || ! mv -f -- "$tmp_unit" "$unit"; then rm -f -- "$tmp_unit"; return 1; fi
    systemctl daemon-reload >/dev/null 2>&1 || return 1
    if systemctl enable --now "$(otter_unit_name "$tag").service" >/dev/null 2>&1; then
      local _attempt
      for _attempt in 1 2 3 4 5; do otter_node_ready "$tag" && return 0; sleep 1; done
      otter_stop_node "$tag" || true
      return 1
    fi
    print_warn "otter 服务启动失败：$(otter_unit_name "$tag").service（journalctl -u $(otter_unit_name "$tag") 查看原因）"
    return 1
  fi
  pidfile="$(otter_node_file "$tag" pid)"
  local -a launch=("$bin" run --config "$dir/server.toml")
  [ -z "$compat_env" ] || launch=(env "$compat_env" "${launch[@]}")
  managed_spawn "$pidfile" "$dir/server.log" "${launch[@]}" || return 1
  managed_wait_exec "$pidfile" otter_proc_matches "$tag" || return 1
  local _attempt
  for _attempt in 1 2 3 4 5; do otter_node_ready "$tag" && return 0; sleep 1; done
  otter_stop_node "$tag" || true
  return 1
}

otter_stop_node() {
  local tag="$1" unit pid birth identity state
  unit="$(otter_service_unit "$tag")"
  if systemd_available; then
    for unit in "$unit" "$(otter_legacy_service_unit "$tag" 2>/dev/null || true)"; do
      [ -n "$unit" ] || continue
      [ -e "$unit" ] || continue
      otter_unit_owned "$unit" "$tag" || return 1
      state="$(systemctl show -p ActiveState --value "${unit##*/}" 2>/dev/null)" || return 1
      case "$state" in
        active|activating|reloading)
          identity="$(otter_node_identity "$tag")" || return 1 ;;
        inactive|failed|deactivating) ;;
        *) return 1 ;;
      esac
      systemctl disable --now "${unit##*/}" >/dev/null 2>&1 || return 1
    done
  fi
  if identity="$(otter_node_identity "$tag")"; then
    read -r pid birth <<<"$identity"
    managed_pid_stop "$pid" "$birth" || return 1
  fi
  rm -f -- "$(otter_node_file "$tag" pid)"
}

otter_status_line() {
  local tag="$1" dir port state
  dir="$(otter_node_dir "$tag")"
  port="$(node_value "$tag" port 2>/dev/null || true)"
  state="stopped"
  if otter_node_running "$tag"; then
    state="running"
  fi
  printf '  %-14s 端口 %-6s %s\n' "$tag" "${port:-?}" "$state"
}

otter_sync_all() {
  local tag tags rc=0
  tags="$(iter_node_tags)" || return 1
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ "$(node_value "$tag" protocol 2>/dev/null || true)" = "otter" ] || continue
    otter_start_node "$tag" || { print_err "Otter 侧车未就绪：$tag"; rc=1; }
  done <<<"$tags"
  return "$rc"
}

otter_stop_all() {
  local tag tags rc=0
  tags="$(iter_node_tags)" || return 1
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ "$(node_value "$tag" protocol 2>/dev/null || true)" = "otter" ] || continue
    otter_stop_node "$tag" || rc=1
  done <<<"$tags"
  return "$rc"
}

# 创建/更新一个 otter 节点所需的全部文件（不落库，数据库写入由调用方完成）。
# otter 官方 Release 只提供 glibc 构建：musl(Alpine) 与 glibc < 2.34 无法加载
# （Error relocating otter-server: __res_init: symbol not found）。
otter_libc_kind() {
  # set -o pipefail 下 `ldd --version` 在 musl 上以非零退出（只打印 usage），
  # 管道整体会被判失败，必须先取到文本再判断。
  local out
  out="$(ldd --version 2>&1 | head -n 1 || true)"
  case "$out" in
  *[Mm]usl*) printf 'musl\n' ;;
  *) printf 'glibc\n' ;;
  esac
}

otter_glibc_version() {
  local v
  v="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# musl(Alpine) 不提供 glibc 的 __res_init，官方 glibc 构建无法加载
# （Error relocating otter-server: __res_init: symbol not found）。
# 这里内置一个仅导出该符号的最小兼容库（gzip+base64），按架构落地并在启动时 LD_PRELOAD。
OTTER_COMPAT_X86_64_SHA256='75c08de38b896781279d65dc94dc701e1a26c54cf87a4998ac19a44402a84926'
OTTER_COMPAT_AARCH64_SHA256='2ee8511c6fa080e5d3a764566a8851b3b37159fb9ebf091f33e0c4277e6b8c23'

otter_compat_expected_sha() {
  case "$(uname -m)" in
  x86_64) printf '%s\n' "$OTTER_COMPAT_X86_64_SHA256" ;;
  aarch64) printf '%s\n' "$OTTER_COMPAT_AARCH64_SHA256" ;;
  *) return 1 ;;
  esac
}

otter_compat_payload() {
  case "$(uname -m)" in
  x86_64) printf '%s' 'H4sIAAAAAAACCu1bX2gcRRif3fsb0+QumoNqqrfaIhZxc5UK0fbShNNkxTbENgcRide93F5u4f6EvY0kAWlAI5QQ7ZNFn3xQEHzJY1oQLgTzXvqSFyEvhVZBkwdLpJh1dvebu9kx65WiD8X5we5vvm/mN9/s7Owcx3575a3zI6IgIIIAGkQtC6Eh4J0U7RtAnfjci55y2gaRP8ZDXkZxl2xdiLJZPi54mdY58STwMzyBvEzrwvY4ZBjPoJfXIY4kenUi6C6D7vIgw4KXoyAPwvEd9McymU7CrG4b2rF8AnmZzP2lO2bhUeKNg85vPnuRl0m8d7EujB4e5PZehHh+92FN8LJAxZVgzYyOZbFfaASpepGxgzDmALT/8JLxwsD6s5990/PDF+bnfz74au3HMQT1YWp9oCVcDg4LdjkC8/T82fD1G6t73b/c/q3b7/rS1NTROO/jP+7jj/j4Cz7+RXw8iUeZ6HHtTvBfceY80pp41JrPOOpAUg/TUa6oV3WUe3viQq6gGdqMXjc1Y+JCplyrahNqvqy5dYfX5KbnVbsDtawv2marh1zRUCtaTq8Wa9jv563jom7S64Cszx0Y/yTjX4p7N6gos2Ftn3M5TK0Jpz/KL1L+u5Q/QPl3KT+9z+1T/hDi4ODg4ODg4ODgeDwwPrnpsZXV9F6/TaGfbXp930woK6Etu7zcMDusnVhyyW63CYzbbzjtX7tp08kD5equsvHrOWVjP6AIW8qtA7MXd/ARdBC1doqx5Jst/VL6S1yF5kazysfpEbuoXL1jdikr6Tw2rMRpfL47Y1kWru63q3HdavqDmF0nYXsr9B4+C1Okv81iUY4lP3GuJZYcQlgWd2QvZvEYx5yhppMxJ4yVuI//hU7dG8DdE829l7GRxZXrtjW1yc4PBwcHBwcHBwcHBwcHB8fjCKEvcMZ+T2q/I0vsWRZ5P0ze9wqLF5EwHxf6jkSi13CjY8g9ftq1LOdd43B3/FMx0xUewQ34dHJwcHBwcHBwcHBwcPxvQPI1SX7mEVIBdheYJP/0abBJ3mcf2OS/5DPAJP/zGFP/+4FVcwqQtElyMaOQrElylFNQ/wTYy8AkX/YocAT4WtAbpwHcwbR/jhnPA8sdD8k5/QPswH803yQP/ZEx5NJoJvOG9NJweVavatKp0/KrcuokMEJyvVQ3DVPNI7laMzV5pjonzxq1Wc0wFyhXfk4vF17RC8ixSmq9hOTCQrW+UHHZNJBsaGXVNpDsZPzKpjaPz07usayVIC+4VDBaltsypxqGuuC2JGXcjVrRp3G4Gu6joJoqkvP1OpKna5WKVjX/jfnthDVBcoX98uoRsw4QtT5ovV8+PwH7LcUpfNzHa6iZqxzwcorRsfHPwDWIzHNAeBu1nhuB0pP1nYFQIvNcEV5m4gmM/Q6MTWSeK8INn/GT+FlE5eZT+wjhQJv47zP6eJxhRsCkyyOV0ZN9i3C7+DPga94/ycu9be7/HKM/Knn5bJv1Z38H0E2Ns/m9hXx4+yjDK/iIUXqyD08+pP468ubUN7+bId/TCMy+zdyHr+H6ib4BefeNfs/25Rv/W0bfFKT+efwE34OP6CXQR0E/zrSXGHsN4v9tn0h5f8/Y9UPzYb8dJ0B/o836+wvZQSP44DUAAA==' ;;
  aarch64) printf '%s' 'H4sIAAAAAAACCu3VX2hbVRzA8XNv0jRbZ+1mZZ0bW1r3UEFDlYKdTpd0alQ2maWCL5qmS7oG0rQkmWzrw6Y4FJyyMmET3Bi++AeEPRTsBLXb02AoQnFMYWMOlMEmRqfS4NJ4cu+5zb1nzTpBfPp+4OaX87vnd+7Nuefc7H1yy1OmYQiHT3wmai0hIiqed2Ujokc0ys+7RauVbRD1BRu9Uahxqp8BeRTLdrZYNjyxzbTz20xvnanqxJxKzxmeeFw1nRhU3fzqOKPyelwvvNGv4rafCsnq956A3dZjt/BGp+55WRcQt69FxT51vXrz0qLmw4mG67qt1vMTIvbcC+KXN3+fOdL6xcn8G+9FTz770qcrxqOfC3U+6Jp/sU9+90eNam6JPJbKo31j4PDJt39rvjrza/Ot7tknV8GUf6H8cvWkah6TR2iBMbbUyd9bJ99YJ5+sk98jjxXyl4UC3vWw18rffP+GlV8qOvWHFx9KZ9Mi/kz/1ngylUvtSOcLqVz/1s2Z0WyqPzGYSdnnFj4T374rUR0gkUnvqTZrI8SHcomRVDydHRqV+XrZvPyaLrjXgU/d9zW1+Wa1/IH5TWl68k77fEXtQ7+9JhyXXHn31Fxx5d37vejKu6ds1pVvdOWnVN7Urjvtyruve8aVd49THv/q47JPTJTHT3007Yufm78fmS/KsPyHWKnl9OMTIXPduXUh33fOYZ27KM9dts9Z7cuybW6qtX+W7Q67LRfEQbmwJuQr8mC7jJuEuDotRP+Psl/7bKyUEGKy6DM+EbKvdR9a/3Yhznbc2DsTXfbqW+03oodOyf6XZW3vH7HSoFVrzteWx7+0ftP1JlG6S9YPdEQ2yMf18CXZX1yLleRWnbTGF5HSN5XK4e/lYZ0rqnNCnpteNXFW5kNiX99Ah9hwvSlSKo+ftubI6nsjVooYYrI6f4Y1ljhYvWZ7RExUa6dlbXVO5fgrv5aHfEH02ffmnW9jte/RbvXuvzJXqVT3cVulUhmQsV/G6mKdlPGItXYqlSntPWfs6RP+XWuN1cvWWbk2ebwrx+ly9btfHidkbqPKhdT/0fk5+zoi2hw66j/m6z1k9l+8MGO9q9aod0GrvKb1Tn6iueWoecyIXbzQ7Iz7ujw65fmgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA4rjXY8YCKy1R+ym/HO1S7M2DHVapdLBtWXK3aQRXvUXFWnV+jnf9zrjJq1dunRYMzvs+O6jIiZNpxqWrvV7FJxTYVVZk4XrEHVGXiaRVbVWxUcaWKY35v/oTPe5/TKi7RrrdW+z1/V+zfo36OKKm2739+jt/6F45izviXI9kzGNu8+ZFQZzQzls6mQg92hx8Kd92nohDh/HC+kCskBkU4O1pIhXdkd4YHd6YzyQfSSWG1hhP5YRFO7s7md4/YsZAT4Vwqk6g21LexTEGE09m0/CykdsnPIdkQ4dRwfCiXGEnFh5O5WsvuGU/kconddk/nuxwwMZLeLi88KsdIJgoJER7M50V4++jISCpb+E/mt0mtFWd9nTG8cb3W36+1q+vmL7k2nHpn/TuxS1vPQa2+U92Dqe0PJwaN2nV9rnpn3XapvKntNyfu166nr5oeNbap7RcnTte5f+f6vaq+V9t/TnzaVd+yQP0WdU8B7f3kxJZF5j+m1ev7ZJvWXx+vT6sPNXhjUJuwkFb/olbvvE+duNj9v6zqnfnvCXhj9yL1Ga1+LOCNR7T++vp7RR7NrufrvP+L5YX7B7X4mjzudNU7/w+zt1n/jpq7+feq816bU+9/w/u7g9pzPKx+v/5/cbxitwcWuf77Wn1tJo1b3r/jA5Wr7Q9TRWN+f92q/kN1pa6b+nn/Z/X9644L/SetVz1OLLL//wGHBALeGAYBAA==' ;;
  *) return 1 ;;
  esac
}

otter_compat_lib() {
  printf '%s/librescompat.so\n' "$(otter_bin_dir)"
}

# musl 上执行 glibc 二进制还需要 gcompat 提供 ELF 解释器与基础符号。
otter_ensure_gcompat() {
  if [ "$(otter_libc_kind)" != "musl" ]; then
    return 0
  fi
  command -v apk >/dev/null 2>&1 || return 1
  apk info -e gcompat >/dev/null 2>&1 && return 0
  print_info "musl 系统缺少 gcompat，正在安装（otter 需要 glibc 兼容层）……"
  apk add --no-cache gcompat >/dev/null 2>&1 || return 1
  apk info -e gcompat >/dev/null 2>&1
}

otter_compat_required() {
  [ "$(otter_libc_kind)" = "musl" ]
}

otter_compat_file_ok() {
  local file="$1" want
  [ -f "$file" ] || return 1
  want="$(otter_compat_expected_sha)" || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    [ "$(sha256sum "$file" | awk '{print $1}')" = "$want" ] || return 1
  fi
  return 0
}

otter_ensure_compat_lib() {
  local lib payload tmp
  lib="$(otter_compat_lib)"
  otter_compat_file_ok "$lib" && return 0
  payload="$(otter_compat_payload)" || return 1
  mkdir -p "$(otter_bin_dir)" || return 1
  tmp="${lib}.tmp.$$"
  if ! (printf '%s' "$payload" | base64 -d | gzip -dc >"$tmp") 2>/dev/null; then
    rm -f -- "$tmp"
    print_err "解压 otter 兼容库失败（需要 base64 与 gzip）。"
    return 1
  fi
  chmod 0644 "$tmp" 2>/dev/null || true
  if ! otter_compat_file_ok "$tmp"; then
    rm -f -- "$tmp"
    print_err "otter 兼容库校验失败。"
    return 1
  fi
  mv -f -- "$tmp" "$lib"
}

otter_platform_supported() {
  case "$(uname -m)" in
  x86_64 | amd64 | aarch64 | arm64) return 0 ;;
  *) return 1 ;;
  esac
}

otter_platform_reason() {
  local arch kind glibc
  arch="$(uname -m)"
  case "$arch" in
  x86_64 | aarch64) ;;
  *) printf 'otter 仅支持 x86_64/aarch64（当前 %s）' "$arch"; return 0 ;;
  esac
  kind="$(otter_libc_kind)"
  glibc="$(otter_glibc_version 2>/dev/null)" || glibc="?"
  if [ "$kind" = "musl" ]; then
    printf 'Otter 静态构建不可用，回退官方二进制时缺兼容库（musl，glibc %s）' "$glibc"
    return 0
  fi
  printf 'Otter 静态构建不可用，官方二进制需要 glibc >= 2.34（当前 %s）' "$glibc"
}

otter_prepare_node() {
  if ! otter_platform_supported; then
    print_warn "$(otter_platform_reason)；本机跳过 Otter，其余节点不受影响。"
    return 1
  fi
  local tag="$1" port="$2" sni="$3" advertise="$4" quic="$5" token="$6" display_name="${7:-}"
  local dir profile
  profile="$(otter_resolve_quic_window "${8:-}")" || return 1
  dir="$(otter_node_dir "$tag")"
  mkdir -p "$dir" || return 1
  chmod 700 "$dir" 2>/dev/null || true
  if [ -z "$token" ]; then
    token="$(otter_new_token)" || return 1
  fi
  if [ ! -f "$dir/server.crt" ] || [ ! -f "$dir/server.key" ]; then
    otter_generate_cert "$dir" "$sni" || return 1
  fi
  otter_write_server_toml "$dir" "$port" "$token" "$quic" "$profile" || return 1
  otter_write_invitation "$dir" "$advertise" "$sni" "$token" "$quic" "$display_name" || return 1
  otter_link_from_invitation "$dir" "$sni" "$display_name" >"$dir/link.txt" || return 1
  chmod 600 "$dir/link.txt" 2>/dev/null || true
  printf '%s\n' "$token" >"$dir/token" || return 1
  chmod 600 "$dir/token" 2>/dev/null || true
  return 0
}

otter_node_link() {
  local tag="$1" file
  file="$(otter_node_file "$tag" link.txt)"
  [ -f "$file" ] || return 1
  head -1 "$file"
}

otter_remove_node() {
  local tag="$1" dir unit legacy
  dir="$(otter_node_dir "$tag")"
  otter_stop_node "$tag" || return 1
  unit="$(otter_service_unit "$tag")"
  legacy="$(otter_legacy_service_unit "$tag" 2>/dev/null || true)"
  if [ -e "$unit" ]; then otter_unit_owned "$unit" "$tag" && rm -f -- "$unit" || return 1; fi
  [ -z "$legacy" ] || rm -f -- "$legacy" || return 1
  if systemd_available; then systemctl daemon-reload >/dev/null 2>&1 || return 1; fi
  rm -rf -- "$dir"
}

otter_remove_all() {
  local tag tags
  tags="$(iter_node_tags)" || return 1
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    [ "$(node_value "$tag" protocol)" = otter ] || continue
    otter_remove_node "$tag" || return 1
  done <<<"$tags"
  rm -rf -- "$(otter_root_dir)"
}
