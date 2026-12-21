#!/usr/bin/env bash
set -eEuo pipefail

cli_add_usage() {
  cat <<'EOF'
用法: sbm add --protocol PROTOCOL [选项]

协议:
  reality       VLESS+Vision+Reality (TCP)
  snell         Snell v6 (TCP，默认)
  snell-v5      Snell v5（兼容旧客户端）
  snell-v6      Snell v6
  anytls        AnyTLS (TCP)
  tuic          TUIC v5 (UDP)
  hysteria2     Hysteria2 (UDP)
  socks5        SOCKS5 (TCP)
  argo          VLESS + Argo 临时隧道
  ws            VLESS + WS-TLS (CDN 中转)
  ws-cdn        同 ws（VLESS + WS-TLS CDN 中转）

选项:
  --port PORT          监听端口；省略随机选择
  --name NAME          节点名称
  --sni DOMAIN         SNI；Reality 可用 auto 自动检测
  --uuid UUID          指定 UUID
  --password VALUE     指定密码
  --socks5-username U  SOCKS5 用户名
  --socks5-password P  SOCKS5 密码
  --server-ip IP       分享链接使用的服务器 IP
  --direct-host HOST   直连协议使用的域名
  --argo-cdn-host HOST Argo 优选域名
  --argo-cdn-port PORT Argo 优选端口
EOF
}

random_free_port() {
  local p
  # BUG-04：复用 port_available（含元数据端口与 TCP+UDP 双查），
  # 旧实现只看 TCP 监听，可能返回一个正被 TUIC/HY2 占用的 UDP 端口。
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    p=$(( (RANDOM * 32768 + RANDOM) % 50000 + 10000 ))
    if port_available "${p}"; then
      printf '%s' "${p}"
      return 0
    fi
  done
  port_available 443 || return 1
  printf '%s' "443"
}

sni_candidates() {
  cat <<'EOF'
www.sinet.ad.jp
www.osaka-u.ac.jp
www.kyushu-u.ac.jp
www.nus.edu.sg
www.hku.hk
www.hkust.edu.hk
www.polyu.edu.hk
www.cmu.edu
www.waikato.ac.nz
www.ncku.edu.tw
www.ncu.edu.tw
www.ethz.ch
EOF
}

detect_sni_best() {
  local host timing best tmp index=0 pid
  local -a pids=()
  command -v curl >/dev/null 2>&1 || return 1
  tmp="$(mktemp -d 2>/dev/null)" || return 1
  while IFS= read -r host; do
    [ -n "${host}" ] || continue
    (
      timing="$(curl -fsS --head --http2 --tlsv1.3 -o /dev/null --connect-timeout 3 --max-time 6 \
        -w '%{time_appconnect}\t%{http_version}' "https://${host}" 2>/dev/null)" || exit 0
      printf '%s\t%s\n' "${host}" "${timing}" >"${tmp}/${index}"
    ) &
    pids+=("$!")
    index=$((index + 1))
  done < <(sni_candidates)
  for pid in "${pids[@]}"; do
    wait "${pid}" 2>/dev/null || true
  done
  best="$(LC_ALL=C awk -F '\t' '
    NF == 3 && $3 == "2" && $2 ~ /^[0-9]+([.][0-9]+)?$/ && $2 + 0 > 0 && (!fastest || $2 + 0 < fastest) {
      fastest = $2 + 0
      host = $1
    }
    END { if (host != "") print host }
  ' "${tmp}"/* 2>/dev/null)" || best=""
  rm -rf -- "${tmp}"
  [ -n "${best}" ] || return 1
  printf '%s' "${best}"
}

cli_sni() {
  local best
  print_info "正在检测 Reality SNI 候选（TLS 1.3 + HTTP/2）..."
  if best="$(detect_sni_best)"; then
    print_ok "推荐 SNI：${best}"
  else
    print_warn "自动检测失败，建议使用 ${DEFAULT_TLS_SERVER}"
    return 1
  fi
}

cli_add() {
  require_root
  local protocol="" port="" name="" sni="" uuid="" password="" s5user="" s5pass="" server_ip="" direct_host="" argo_host="" argo_port="" port_supplied=false
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --protocol|--port|--name|--sni|--uuid|--password|--socks5-username|--socks5-password|--server-ip|--direct-host|--argo-cdn-host|--argo-cdn-port)
        [ "$#" -ge 2 ] || { print_err "$1 缺少参数值"; return 2; }
        ;;
    esac
    case "$1" in
      --protocol) protocol="${2:-}"; shift 2 ;;
      --port) port="$2"; port_supplied=true; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      --sni) sni="${2:-}"; shift 2 ;;
      --uuid) uuid="${2:-}"; shift 2 ;;
      --password) password="${2:-}"; shift 2 ;;
      --socks5-username) s5user="${2:-}"; shift 2 ;;
      --socks5-password) s5pass="${2:-}"; shift 2 ;;
      --server-ip) server_ip="${2:-}"; shift 2 ;;
      --direct-host) direct_host="${2:-}"; shift 2 ;;
      --argo-cdn-host) argo_host="${2:-}"; shift 2 ;;
      --argo-cdn-port) argo_port="${2:-}"; shift 2 ;;
      -h|--help) cli_add_usage; return 0 ;;
      *) print_err "未知参数：$1"; cli_add_usage; return 2 ;;
    esac
  done
  [ -n "${protocol}" ] || { print_err "缺少 --protocol"; cli_add_usage; return 2; }
  if [ "$port_supplied" = false ]; then
    port="$(random_free_port)" || { print_err "未找到可用端口"; return 1; }
  fi
  if ! [[ "${port}" =~ ^[0-9]{1,5}$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
    print_err "端口无效：${port}"; return 2
  fi
  port=$((10#$port))
  [ -n "${name}" ] || name="${protocol}-${port}"
  if [ "${sni}" = "auto" ]; then
    sni="$(detect_sni_best || printf '%s' "$DEFAULT_TLS_SERVER")"
  fi
  export name
  [ -n "${uuid}" ] && export uuid
  [ -n "${password}" ] && export passwd="${password}"
  [ -n "${server_ip}" ] && export server_ip
  [ -n "${direct_host}" ] && export direct_host
  case "${protocol,,}" in
    reality|vless-reality)
      export vlrt="${port}"
      [ -n "${sni}" ] && export vl_sni="${sni}"
      ;;
    snell|snell-v6)
      export snpt="${port}"
      export sn_version="6"
      ;;
    snell-v5)
      export snpt="${port}"
      export sn_version="5"
      ;;
    anytls)
      export anypt="${port}"
      [ -n "${sni}" ] && export any_sni="${sni}"
      ;;
    tuic|tuic-v5)
      export tupt="${port}"
      [ -n "${sni}" ] && export tu_sni="${sni}"
      ;;
    hysteria2|hy2)
      export hypt="${port}"
      [ -n "${sni}" ] && export hy_sni="${sni}"
      ;;
    socks5)
      export socks5pt="${port}"
      [ -n "${s5user}" ] && export socks5_username="${s5user}"
      [ -n "${s5pass}" ] && export socks5_password="${s5pass}"
      ;;
    argo|vless-argo)
      export argo="vlpt" argo_pt="${port}"
      [ -n "${argo_host}" ] && export argo_cdn_host="${argo_host}"
      [ -n "${argo_port}" ] && export argo_cdn_port="${argo_port}"
      ;;
    ws|ws-cdn|vless-ws|vless-ws-tls)
      export wspt="${port}" ws_mode="cdn"
      [ -n "${sni}" ] && export ws_host="${sni}"
      ;;
    *)
      print_err "不支持的协议：${protocol}"
      print_info "可选协议：reality snell snell-v5 snell-v6 anytls tuic hysteria2 socks5 argo ws ws-cdn"
      return 2
      ;;
  esac
  auto_install ins
}

cli_status() {
  local format="table" n=0 state cc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --format)
        [ "$#" -ge 2 ] || { print_err "--format 缺少参数值（可选 table/json/tsv）"; return 2; }
        format="$2"
        shift 2
        ;;
      --json) format="json"; shift ;;
      --tsv) format="tsv"; shift ;;
      *) shift ;;
    esac
  done
  init_storage
  n="$(jq 'length' "${NODES_FILE}" 2>/dev/null || printf '0')"
  state="$(service_state)"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf 'unknown')"
  case "${format}" in
    json)
      jq -n \
        --arg version "${SCRIPT_VERSION}" \
        --arg service "${state}" \
        --arg nodes "${n}" \
        --arg config "${CONFIG_FILE}" \
        --arg congestion "${cc}" \
        '{version:$version,service:$service,nodes:($nodes|tonumber),config:$config,congestion:$congestion}'
      ;;
    tsv)
      printf '%s\t%s\t%s\t%s\t%s\n' "${SCRIPT_VERSION}" "${state}" "${n}" "${CONFIG_FILE}" "${cc}"
      ;;
    *)
      printf '版本: %s\n' "${SCRIPT_VERSION}"
      printf '服务: %s\n' "${state}"
      printf '节点: %s\n' "${n}"
      printf '配置: %s\n' "${CONFIG_FILE}"
      ;;
  esac
}

# 服务未运行时的可操作原因线索：配置校验已通过但启动失败，最高频是端口冲突
# （实测：clash api 127.0.0.1:19990 被 mm/mihomo 占用 → sing-box external controller
# 绑定失败无限重启）；其次是端口被其他入站占用。其余给出最近一条服务错误日志。
doctor_service_failure_hint() {
  local ctl port owner last
  ctl="$(jq -r '.experimental.clash_api.external_controller // empty' "${CONFIG_FILE}" 2>/dev/null || true)"
  port="${ctl##*:}"
  if [ -n "${port}" ] && [[ "${port}" =~ ^[0-9]+$ ]] && system_has_port "${port}"; then
    owner="$(port_owner_name "${port}")"
    if [ -n "${owner}" ] && [ "${owner}" != "sing-box" ]; then
      print_warn "疑似原因：clash api 端口 ${port} 已被 ${owner} 占用（external_controller=${ctl}）。"
      print_info "处理：重新执行 sbm rep（自动换口），或先停掉占用方后 sbm restart。"
      return 0
    fi
  fi
  if systemd_available && command_exists journalctl; then
    last="$(journalctl -u "${SERVICE_NAME}" --no-pager -n 60 2>/dev/null |
      grep -E "FATAL|ERROR|Fatal|error" | tail -n 1 || true)"
    if [ -n "${last}" ]; then
      print_info "最近服务错误：${last:0:200}"
      return 0
    fi
  fi
  if [ -s "${LOG_DIR}/stop_reason.log" ]; then
    print_info "最近停止原因：$(tail -n 1 "${LOG_DIR}/stop_reason.log" | head -c 200)"
  fi
}

cli_doctor() {
  local fail=0
  printf '== %s doctor ==\n' "${SCRIPT_VERSION}"
  if [ -x "${SINGBOX_BIN}" ]; then
    print_ok "内核可执行"
  else
    print_err "内核不可执行：${SINGBOX_BIN}"
    fail=1
  fi
  if [ -s "${CONFIG_FILE}" ]; then
    print_ok "配置文件存在"
  else
    print_err "配置文件缺失：${CONFIG_FILE}"
    fail=1
  fi
  if [ -x "${SINGBOX_BIN}" ] && [ -s "${CONFIG_FILE}" ]; then
    # P3：本项目只有 sing-box 内核，mihomo -t 分支是 sbm 之外的残留，永远不可达
    if run_bounded "${SINGBOX_BIN}" check -c "${CONFIG_FILE}" >/dev/null 2>&1; then
      print_ok "配置校验通过"
    else
      print_err "配置校验失败"
      fail=1
    fi
  fi
  if declare -F resource_memory_snapshot >/dev/null; then resource_memory_snapshot; fi
  if [ -f "${BASE_DIR}/.update-stage" ]; then
    print_warn "存在未完成升级回执：$(cat "${BASE_DIR}/.update-stage")；执行 sbm core 继续。"
  fi
  case "$(service_state)" in
    *运行中*) print_ok "服务运行中" ;;
    *)
      print_err "服务未运行"
      doctor_service_failure_hint
      fail=1
      ;;
  esac
  # 附加健康检查（仅告警不改变基础错误码语义）
  local warn=0 cert avail_mb cc
  if argo_required && [ ! -x "${CLOUDFLARED_BIN}" ]; then
    print_err "已启用 Argo 但缺少 cloudflared：${CLOUDFLARED_BIN}"
    fail=1
  fi
  if [ -d "${CERT_DIR}" ] && command_exists openssl; then
    while IFS= read -r cert; do
      [ -n "${cert}" ] || continue
      if ! openssl x509 -in "${cert}" -noout -checkend 604800 >/dev/null 2>&1; then
        print_warn "证书已过期或将于 7 天内到期：${cert}"
        warn=$((warn + 1))
      fi
    done < <(find "${CERT_DIR}" -maxdepth 1 -type f -name '*.crt' 2>/dev/null)
  fi
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [ -n "${cc}" ]; then
    if [ "${cc}" = "bbr" ]; then
      print_ok "内核拥塞控制：${cc}"
    else
      print_info "内核拥塞控制：${cc}（可在菜单 7 启用 BBR）"
    fi
  fi
  avail_mb="$(df -Pm "${BASE_DIR}" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
  if [[ "${avail_mb}" =~ ^[0-9]+$ ]] && [ "${avail_mb}" -lt 200 ]; then
    print_warn "磁盘剩余空间较低：${avail_mb}MB（建议清理日志/缓存）"
    warn=$((warn + 1))
  fi
  if [ "${fail}" -eq 0 ]; then
    if [ "${warn}" -gt 0 ]; then
      print_ok "doctor 检查通过（含 ${warn} 项提醒）"
    else
      print_ok "doctor 检查通过"
    fi
  else
    print_warn "doctor 检查发现问题"
  fi
  return "${fail}"
}

cli_fw_usage() {
  cat <<'EOF'
用法: sbm fw list
      sbm fw open --port PORT [--proto tcp|udp]
      sbm fw close --port PORT [--proto tcp|udp]

优先使用 ufw/firewalld；裸 iptables 规则仅当前运行期生效。
EOF
}

cli_fw() {
  require_root
  local cmd="${1:-list}" port="" proto="tcp"
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --port)
        # BUG-04：$# < 2 时 shift 2 会失败并触发 ERR 陷阱（脚本直接退出）
        [ "$#" -ge 2 ] || { print_err "--port 缺少参数值"; return 2; }
        port="$2"
        shift 2
        ;;
      --proto)
        [ "$#" -ge 2 ] || { print_err "--proto 缺少参数值"; return 2; }
        proto="$2"
        shift 2
        ;;
      -h|--help) cli_fw_usage; return 0 ;;
      *) print_err "未知参数：$1"; cli_fw_usage; return 2 ;;
    esac
  done
  case "${cmd}" in
    list)
      if [ "$(fw_backend)" = "ufw" ]; then ufw status
      elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --list-all
      elif command -v iptables >/dev/null 2>&1; then iptables -S INPUT
      else print_warn "未检测到 ufw/firewalld/iptables"; return 0
      fi
      ;;
    open|close)
      [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ] ||
        { print_err "--port 必须是 1-65535 的整数"; return 2; }
      case "${proto}" in tcp|udp) ;; *) print_err "--proto 仅支持 tcp/udp"; return 2 ;; esac
      if fw_apply_port "${cmd}" "${proto}" "${port}"; then
        # 只有裸 iptables 后端需要提示持久化（ufw/firewalld 自带持久化）
        if [ "$(fw_backend)" = "iptables" ]; then
          print_warn "裸 iptables 规则不会自动持久化，请自行保存（iptables-save）。"
        fi
        print_ok "防火墙${cmd}：${port}/${proto}"
      else
        print_warn "未检测到可用的防火墙工具"; return 1
      fi
      ;;
    *) print_err "未知 fw 子命令：${cmd}"; cli_fw_usage; return 2 ;;
  esac
}
