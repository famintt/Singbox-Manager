#!/usr/bin/env bash
set -eEuo pipefail

umask 077

wipe_records() {
  local file tmp
  for file in "$NODES_FILE" "$SECRETS_FILE"; do
    tmp="$(mktemp "${BASE_DIR}/.records.XXXXXX")" || return 1
    if ! printf '{}\n' >"$tmp" || ! chmod 600 "$tmp" || ! mv "$tmp" "$file"; then
      rm -f "$tmp"
      return 1
    fi
  done
  invalidate_port_caches
}

rollback_node_deletion() {
  rollback_auto_install || print_err "删除失败且恢复未完成，事务标记已保留。"
  release_lock
}

remove_node_certificates_checked() {
  local tag="$1" cert_file="$2" key_file="$3" path
  remove_node_certificates "$tag" "$cert_file" "$key_file" || return 1
  # The legacy helper can mask failure removing the first file; verify both managed paths.
  for path in "$cert_file" "$key_file"; do
    if [ -n "$path" ] && managed_cert_path "$tag" "$path" && { [ -e "$path" ] || [ -L "$path" ]; }; then
      return 1
    fi
  done
}

delete_all_nodes() {
  local tag cert_file key_file tags snapshot
  init_storage || return 1
  acquire_lock || return 1
  if ! snapshot="$(backup_state)" || ! begin_auto_install_transaction "$snapshot"; then
    release_lock || true
    return 1
  fi
  tags="$(iter_node_tags)" || { rollback_node_deletion || true; return 1; }
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    stop_argo_node "$tag" || { rollback_node_deletion || true; return 1; }
    otter_remove_node "$tag" || true
    cert_file="$(node_value "$tag" certificate_path)" || { rollback_node_deletion || true; return 1; }
    key_file="$(node_value "$tag" key_path)" || { rollback_node_deletion || true; return 1; }
    remove_node_certificates_checked "$tag" "$cert_file" "$key_file" || { rollback_node_deletion || true; return 1; }
  done <<<"$tags"
  if ! wipe_records || ! render_config || ! reload_service || ! sanitize_permissions || ! commit_auto_install_transaction; then
    rollback_node_deletion || true
    return 1
  fi
  release_lock || return 1
  print_ok "已删除全部节点（含证书）并重启服务。"
}

print_node_list() {
  local idx=1
  local tag protocol name port public_ip link rows
  if [ -n "$(manager_env_or_setting "direct_host" "")" ] || [ -n "$(manager_env_or_setting "server_ip" "")" ]; then
    public_ip=""
  else
    public_ip="$(get_public_ip)"
  fi
  rows="$(jq -r 'to_entries[] | [.key, (.value.protocol // "" | tostring | gsub("[\t\r\n]"; " ")), (.value.name // "" | tostring | gsub("[\t\r\n]"; " ")), ((.value.port // "") | tostring)] | @tsv' "${NODES_FILE}" 2>/dev/null || true)"
  while IFS=$'\t' read -r tag protocol name port; do
    [ -n "${tag}" ] || continue
    link="$(build_share_link "$tag" "$public_ip")"
    # 名称一行、链接单独一行（链接顶格且前后留空行），方便终端里双击/三击
    # 整行复制；不再把"链接: "前缀和 URL 混在同一行。
    echo "${idx}. ${name} | ${protocol} | 端口: ${port}"
    echo "   标识: ${tag}"
    if [ -n "${link}" ]; then
      printf '%s\n\n' "${link}"
    else
      echo "   （链接暂不可用：Argo 隧道可能尚未分配域名，稍后重试 sbm list）"
      echo
    fi
    idx=$((idx + 1))
  done <<<"${rows}"

  if [ "${idx}" -eq 1 ]; then
    echo "当前没有节点。"
  fi
}

sub_command() {
  local out_file="${1:-}"
  local links="" tag content public_ip
  init_storage
  if [ -n "$(manager_env_or_setting "direct_host" "")" ] || [ -n "$(manager_env_or_setting "server_ip" "")" ]; then
    public_ip=""
  else
    public_ip="$(get_public_ip)"
  fi
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    links+="$(build_share_link "${tag}" "$public_ip")"$'\n'
  done < <(iter_node_tags)
  if [ -z "${links//[$'\n']/}" ]; then
    print_err "当前没有可输出的节点。"
    return 1
  fi
  content="$(printf '%s' "${links}" | base64 | tr -d '\n')"
  if [ -n "${out_file}" ]; then
    printf '%s\n' "${content}" >"${out_file}"
    chmod 600 "${out_file}" 2>/dev/null || true
    print_ok "订阅已写入：${out_file}（节点数：$(printf '%s' "${links}" | grep -c .)）"
  else
    printf '%s\n' "${content}"
  fi
}

select_node_tag() {
  local -a rows
  local idx input tag protocol name port
  mapfile -t rows < <(jq -r 'to_entries[] | [.key, .value.protocol, .value.name, (.value.port|tostring)] | @tsv' "${NODES_FILE}" 2>/dev/null)
  [ "${#rows[@]}" -gt 0 ] || return 1

  idx=1
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r tag protocol name port <<<"${row}"
    printf '%s\n' "${idx}. ${name} | ${protocol} | 端口: ${port}" >&2
    idx=$((idx + 1))
  done

  read -r -p "请选择节点编号: " input || return 1
  if ! [[ "${input}" =~ ^[0-9]+$ ]] || [ "${input}" -lt 1 ] || [ "${input}" -gt "${#rows[@]}" ]; then
    return 1
  fi

  IFS=$'\t' read -r tag _ <<<"${rows[$((input - 1))]}"
  printf '%s' "${tag}"
}

list_nodes() {
  init_storage
  echo
  print_node_list
  echo
}

delete_node() {
  local tag protocol cert_file key_file snapshot
  init_storage || return 1
  tag="$(select_node_tag)" || {
    print_warn "没有可选节点，或输入的编号无效。"
    return 0
  }
  if ! confirm_yes "确认删除节点 ${tag} 吗？"; then
    return 0
  fi

  acquire_lock || return 1
  # Selection precedes confirmation; check again under the lock in case another command changed it.
  if ! json_has_record "$NODES_FILE" "$tag"; then
    release_lock || true
    return 1
  fi
  if ! snapshot="$(backup_state)" || ! begin_auto_install_transaction "$snapshot"; then
    release_lock || true
    return 1
  fi
  protocol="$(node_value "$tag" protocol)" || { rollback_node_deletion || true; return 1; }
  otter_remove_node "$tag" || true
  cert_file="$(node_value "$tag" certificate_path)" || { rollback_node_deletion || true; return 1; }
  key_file="$(node_value "$tag" key_path)" || { rollback_node_deletion || true; return 1; }
  if [ "$protocol" = vless-argo ]; then
    stop_argo_node "$tag" || { rollback_node_deletion || true; return 1; }
  fi
  # Legacy record helpers invalidate caches after writes and can mask an earlier write failure.
  if ! delete_node_records "$tag" || ! jq -e --arg tag "$tag" 'has($tag) | not' "$NODES_FILE" >/dev/null || ! jq -e --arg tag "$tag" 'has($tag) | not' "$SECRETS_FILE" >/dev/null; then
    rollback_node_deletion || true
    return 1
  fi
  if ! remove_node_certificates_checked "$tag" "$cert_file" "$key_file" || ! invalidate_port_caches || ! render_config || ! reload_service || ! sanitize_permissions || ! commit_auto_install_transaction; then
    rollback_node_deletion || true
    return 1
  fi
  release_lock || return 1
  print_ok "已删除节点：${tag}"
}

show_status() {
  local count installed_version cc qdisc
  init_storage
  count="$(jq 'length' "${NODES_FILE}" 2>/dev/null || printf '0')"
  installed_version="${SINGBOX_VERSION#v}"
  if [ -x "${SINGBOX_BIN}" ]; then
    if command_exists timeout; then
      installed_version="$(timeout 5 "${SINGBOX_BIN}" version 2>/dev/null | head -n 1 | awk '{print $NF}' || true)"
    else
      installed_version="$("${SINGBOX_BIN}" version 2>/dev/null | head -n 1 | awk '{print $NF}' || true)"
    fi
    installed_version="${installed_version#v}"
    installed_version="${installed_version:-${SINGBOX_VERSION#v}}"
  fi
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '未知')"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || printf '未知')"
  echo
  echo "项目名称：${PROJECT_NAME}"
  echo "当前版本：${SCRIPT_VERSION}"
  echo "服务状态：$(service_state)"
  echo "节点数量：${count}"
  echo "网络拥塞：${cc} / ${qdisc}"
  if systemd_available; then
    if systemd_timer_active; then
      echo "守护定时器：active (下次触发已调度)"
    else
      echo "守护定时器：inactive (未调度)"
    fi
  elif openrc_available; then
    echo "守护方式：OpenRC + cron"
  else
    echo "守护方式：cron"
  fi
  echo "sing-box 版本：${installed_version}"
  echo "cloudflared 版本：$(cloudflared_installed_version)"
  # 1.2：可观测面处于开态时展示实时连接汇总（本地 127.0.0.1 的 clash_api）
  if clash_api_enabled; then
    # BUG-09：旧实现用 `|| true` 包住命令替换，退出码恒为 0，else 分支永远不可达。
    local _conns=""
    if _conns="$(clash_api_conn_summary)"; then
      echo "实时连接：${_conns:-0 连接}"
    else
      echo "实时连接：不可用（sing-box 未跑或实验面未启用）"
    fi
  fi
  echo
  print_node_list
  echo
}

restart_stack() {
  acquire_lock
  render_config
  start_service
  restart_all_argo_nodes
  sanitize_permissions
  release_lock
}
