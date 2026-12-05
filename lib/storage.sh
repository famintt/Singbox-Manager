#!/usr/bin/env bash
set -eEuo pipefail

umask 077

ensure_dir_mode() {
  local dir="$1"
  local mode="$2"
  if install -d -m "$mode" "$dir" 2>/dev/null; then
    return 0
  fi
  mkdir -p "$dir"
  chmod "$mode" "$dir"
}

ensure_file_mode() {
  local file="$1"
  local mode="$2"
  local default_content="${3:-}"
  if [ ! -f "$file" ]; then
    printf '%s' "$default_content" >"$file"
  fi
  chmod "$mode" "$file"
}

# Never temporarily revoke a running core's access while repairing permissions.
# Read-only CLI calls and a lock contender may overlap a systemd restart.
service_group_permissions_active() {
  [ "${SBM_TEST_MODE:-0}" != 1 ] &&
    declare -F prepare_service_permissions >/dev/null && id singbox-manager >/dev/null 2>&1
}

init_storage() {
  local dir_mode=700 config_mode=600
  if service_group_permissions_active; then
    ensure_service_identity || return 1
    dir_mode=710; config_mode=640
  fi
  ensure_dir_mode "${BASE_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${LIB_DIR}" 700 || return 1
  ensure_dir_mode "${CERT_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${LOG_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${RUNTIME_DIR}" "$dir_mode" || return 1
  ensure_file_mode "${NODES_FILE}" 600 "{}"$'\n' || return 1
  ensure_file_mode "${SECRETS_FILE}" 600 "{}"$'\n' || return 1
  ensure_file_mode "${CONFIG_FILE}" "$config_mode" "{}"$'\n' || return 1
  ensure_file_mode "${SETTING_FILE}" 600 "{}"$'\n' || return 1
  if service_group_permissions_active; then prepare_service_permissions || return 1; fi
}

sanitize_permissions() {
  local dir_mode=700 config_mode=600 cert_mode=600
  if service_group_permissions_active; then
    ensure_service_identity || return 1
    dir_mode=710; config_mode=640; cert_mode=640
  fi
  ensure_dir_mode "${BASE_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${LIB_DIR}" 700 || return 1
  ensure_dir_mode "${CERT_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${LOG_DIR}" "$dir_mode" || return 1
  ensure_dir_mode "${RUNTIME_DIR}" "$dir_mode" || return 1

  [ ! -f "${NODES_FILE}" ] || chmod 600 "${NODES_FILE}" || return 1
  [ ! -f "${SECRETS_FILE}" ] || chmod 600 "${SECRETS_FILE}" || return 1
  [ ! -f "${CONFIG_FILE}" ] || chmod "$config_mode" "${CONFIG_FILE}" || return 1
  [ ! -f "${SETTING_FILE}" ] || chmod 600 "${SETTING_FILE}" || return 1

  find "${CERT_DIR}" -type f \( -name '*.key' -o -name '*.crt' \) -exec chmod "$cert_mode" {} \; || return 1
  find "${RUNTIME_DIR}" -type f -exec chmod 600 {} \; || return 1
  if service_group_permissions_active; then prepare_service_permissions || return 1; fi
}

# mkdir fallback records boot id and /proc start time; age is never ownership proof.
lock_process_identity() {
  local pid="$1" stat_line boot
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  [ -r "/proc/$pid/stat" ] && [ -r /proc/sys/kernel/random/boot_id ] || return 1
  IFS= read -r stat_line 2>/dev/null <"/proc/$pid/stat" || return 1
  IFS= read -r boot </proc/sys/kernel/random/boot_id || return 1
  stat_line="${stat_line##*) }"
  local -a fields
  read -r -a fields <<<"$stat_line"
  [ -n "${fields[19]:-}" ] || return 1
  printf '%s %s %s' "$pid" "$boot" "${fields[19]}"
}

# A fallback directory is a permanent rendezvous, not the lock itself. Every claimant
# publishes its identity in the directory name before choosing a bakery ticket.
# Crashes before ticket publication are therefore attributable; no reaper mutex is needed.
lock_fallback_owner_alive() {
  local owner="$1" pid current
  read -r pid _ <<<"$owner"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  current="$(lock_process_identity "$pid" 2>/dev/null || true)"
  if [ -n "$current" ]; then [ "$current" = "$owner" ]; return $?; fi
  kill -0 "$pid" 2>/dev/null || [ -d "/proc/$pid" ]
}

try_acquire_fallback_lock() {
  local self_pid="${BASHPID}" identity entry other owner number max=0 mine pid
  identity="$(lock_process_identity "$self_pid")" || return 1
  mkdir -p "${LOCK_DIR_FALLBACK}" || return 1
  # Respect an owner recorded by the previous protocol; ownerless directories are unlocked.
  if [ -r "${LOCK_DIR_FALLBACK}/owner" ]; then
    IFS= read -r owner <"${LOCK_DIR_FALLBACK}/owner" || owner=""
    if lock_fallback_owner_alive "$owner"; then return 1; fi
  fi
  entry="${LOCK_DIR_FALLBACK}/ticket.${identity// /.}"
  mkdir "$entry" 2>/dev/null || return 1
  for other in "${LOCK_DIR_FALLBACK}/ticket."*; do
    [ -d "$other" ] || continue
    owner="${other##*/ticket.}" owner="${owner//./ }"
    lock_fallback_owner_alive "$owner" || continue
    number=""
    [ ! -r "$other/number" ] || IFS= read -r number 2>/dev/null <"$other/number" || true
    [[ "$number" =~ ^[1-9][0-9]{0,8}$ ]] || continue
    [ "$number" -le "$max" ] || max="$number"
  done
  mine=$((max + 1))
  if ! printf '%s\n' "$mine" >"$entry/number.tmp" || ! mv "$entry/number.tmp" "$entry/number"; then
    rm -rf -- "$entry"
    return 1
  fi
  for other in "${LOCK_DIR_FALLBACK}/ticket."*; do
    [ -d "$other" ] && [ "$other" != "$entry" ] || continue
    owner="${other##*/ticket.}" owner="${owner//./ }"
    lock_fallback_owner_alive "$owner" || continue
    pid="${owner%% *}"
    number=""
    [ ! -r "$other/number" ] || IFS= read -r number 2>/dev/null <"$other/number" || true
    # A live chooser or an earlier ticket has priority. Never remove its files.
    if ! [[ "$number" =~ ^[1-9][0-9]{0,8}$ ]] || [ "$number" -lt "$mine" ] || { [ "$number" -eq "$mine" ] && [ "$pid" -lt "$self_pid" ]; }; then
      rm -rf -- "$entry"
      return 1
    fi
  done
  LOCK_TICKET="$entry"
}

# Retained for older persisted recovery helpers: dead records do not block ticket acquisition.
reclaim_dead_fallback_lock() {
  local owner=""
  [ ! -r "${LOCK_DIR_FALLBACK}/owner" ] || IFS= read -r owner <"${LOCK_DIR_FALLBACK}/owner" || true
  ! lock_fallback_owner_alive "$owner"
}

try_acquire_lock() {
  if [ "${LOCK_HELD:-false}" = true ]; then
    lock_owned_by_self
    return $?
  fi
  if [ "${LOCK_FILE}" = /run/lock/singbox-manager.lock ]; then
    install -d -m 0755 /run/lock || return 1
  else
    # Custom/test lock paths may not exist yet; never reset an existing parent's mode.
    mkdir -p -- "${LOCK_FILE%/*}" || return 1
  fi
  if command_exists flock; then
    exec {LOCK_FD}>"${LOCK_FILE}" || return 1
    if ! flock -n "${LOCK_FD}" 2>/dev/null; then
      exec {LOCK_FD}>&-
      LOCK_FD=""
      return 1
    fi
  else
    try_acquire_fallback_lock || return 1
  fi
  LOCK_OWNER_PID="${BASHPID}"
  LOCK_HELD=true
  if ! init_storage; then release_lock; return 1; fi
}

acquire_lock() {
  local start_time now
  if [ "${LOCK_HELD:-false}" = true ]; then
    lock_owned_by_self || return 1
    return 0
  fi
  start_time="$(date +%s)"
  until try_acquire_lock; do
    now="$(date +%s)"
    if [ $((now - start_time)) -ge "${LOCK_TIMEOUT}" ]; then
      print_err "在 ${LOCK_TIMEOUT} 秒内无法获取锁。"
      return 1
    fi
    sleep 1
  done
}

lock_owned_by_self() {
  [ "${LOCK_HELD:-false}" = true ] && [ "${LOCK_OWNER_PID:-}" = "${BASHPID}" ]
}

release_lock() {
  lock_owned_by_self || return 0
  if [ -n "${LOCK_FD:-}" ]; then
    flock -u "${LOCK_FD}" || true
    exec {LOCK_FD}>&-
    LOCK_FD=""
  else
    if [ -n "${LOCK_TICKET:-}" ]; then
      rm -rf -- "$LOCK_TICKET" || return 1
      LOCK_TICKET=""
    fi
  fi
  LOCK_HELD=false
  LOCK_OWNER_PID=""
}

json_update() {
  local file="$1"
  shift
  local tmp
  tmp="$(mktemp "${BASE_DIR}/.json.XXXXXX")"
  if ! jq "$@" "$file" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! chmod 600 "${tmp}" || ! mv "${tmp}" "$file"; then
    rm -f "${tmp}"
    return 1
  fi
}

json_set_record() {
  local file="$1"
  local tag="$2"
  local json="$3"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" --argjson value "$json" '.[$tag] = $value'
  invalidate_port_caches_if_defined
}

json_delete_record() {
  local file="$1"
  local tag="$2"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" 'del(.[$tag])'
  invalidate_port_caches_if_defined
}

json_set_field() {
  local file="$1"
  local tag="$2"
  local field="$3"
  local value="$4"
  # shellcheck disable=SC2016
  json_update "$file" --arg tag "$tag" --arg field "$field" --arg value "$value" '.[$tag][$field] = $value'
  invalidate_port_caches_if_defined
}

invalidate_port_caches_if_defined() {
  if declare -F invalidate_port_caches >/dev/null 2>&1; then
    invalidate_port_caches
  fi
}

record_value() {
  local file="$1"
  local tag="$2"
  local field="$3"
  # tr -d '\r'：防御个别平台 jq 输出 CRLF 导致取值带 \r 无法匹配
  jq -r --arg tag "$tag" --arg field "$field" '.[$tag][$field] // empty' "$file" | tr -d '\r'
}

node_value() {
  record_value "${NODES_FILE}" "$1" "$2"
}

secret_value() {
  record_value "${SECRETS_FILE}" "$1" "$2"
}

iter_node_tags() {
  jq -r 'keys[]' "${NODES_FILE}" 2>/dev/null | tr -d '\r'
}

# 9.3：jq 批量化——一次启动输出全部节点 protocol/port/argo_mode（TSV，@tsv 转义 tab/换行）。
# 由调用方定读法（read -r tag protocol port mode），供 watchdog/argo 替代逐节点 node_value 多次 jq。
# 字段顺序与 node_value 语义一致：protocol / port / argo_mode。
node_meta_bulk() {
  if [ ! -f "${NODES_FILE}" ]; then
    return 0
  fi
  jq -r 'to_entries[] | [.key,
       (.value.protocol // ""),
       ((.value.port // "") | tostring),
       (.value.argo_mode // "")] | @tsv' "${NODES_FILE}" 2>/dev/null | tr -d '\r'
}

delete_node_records() {
  local tag="$1"
  json_delete_record "${NODES_FILE}" "$tag"
  json_delete_record "${SECRETS_FILE}" "$tag"
}

# A06：对账只在"能确定记录不存在"时删除。jq -e 在结果 false 与解析失败时都返回非 0，
# 旧实现把"状态文件损坏/读失败"当成"记录不存在"，会连带删掉有效节点或密钥。
# 这里显式分开三态：has=true 保留、has=false 删除、读失败只告警不删。
json_has_record() {
  local file="$1" tag="$2" out
  [ -f "${file}" ] || return 2
  out="$(jq -r --arg tag "${tag}" 'if type == "object" then (has($tag) | tostring) else "null" end' "${file}" 2>/dev/null)" || return 2
  case "${out}" in
  true) return 0 ;;
  false) return 1 ;;
  *) return 2 ;;
  esac
}

reconcile_state() {
  local tag rc
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    rc=0
    json_has_record "${SECRETS_FILE}" "${tag}" || rc=$?
    case "${rc}" in
    0) ;;
    1)
      print_warn "对账：节点 ${tag} 缺少密钥记录，已移除。"
      json_delete_record "${NODES_FILE}" "${tag}" || print_err "对账：移除 ${tag} 失败。"
      ;;
    *)
      print_warn "对账：密钥文件不可读或格式异常，已跳过本轮删除（避免误删节点 ${tag}）。"
      return 1
      ;;
    esac
  done < <(iter_node_tags)
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    rc=0
    json_has_record "${NODES_FILE}" "${tag}" || rc=$?
    case "${rc}" in
    0) ;;
    1)
      print_warn "对账：孤儿密钥 ${tag}，已移除。"
      json_delete_record "${SECRETS_FILE}" "${tag}" || print_err "对账：移除密钥 ${tag} 失败。"
      ;;
    *)
      print_warn "对账：节点文件不可读或格式异常，已跳过本轮删除（避免误删密钥 ${tag}）。"
      return 1
      ;;
    esac
  done < <(jq -r 'if type == "object" then keys[] else empty end' "${SECRETS_FILE}" 2>/dev/null | tr -d '\r')
  return 0
}

validate_snapshot_content() {
  local dir="$1" f cert key rel_cert rel_key cert_pub key_pub pairs symlinks
  for f in nodes.json secrets.json config.json settings.json; do
    [ -f "$dir/$f" ] && [ ! -L "$dir/$f" ] || return 1
    # A file must contain exactly one document; jq -e alone accepts its last result.
    jq -s -e 'length == 1 and (.[0] | type == "object")' "$dir/$f" >/dev/null 2>&1 || return 1
  done
  for f in nodes.json secrets.json; do
    jq -e 'all(.[]; type == "object")' "$dir/$f" >/dev/null 2>&1 || return 1
  done
  [ -d "$dir/certs" ] && [ ! -L "$dir/certs" ] || return 1
  symlinks="$(find "$dir/certs" -type l -print -quit)" || return 1
  [ -z "$symlinks" ] || return 1
  # Capture jq status before iterating. A failing process substitution must never look like no certificates.
  pairs="$(jq -r 'to_entries[].value | select((.certificate_path // .cert_file // "") != "" or (.key_path // .key_file // "") != "") | [(.certificate_path // .cert_file // ""), (.key_path // .key_file // "")] | @tsv' "$dir/nodes.json")" || return 1
  if [ -n "$pairs" ]; then
    while IFS=$'\t' read -r cert key; do
      [ -n "$cert" ] && [ -n "$key" ] || return 1
      case "$cert" in "${CERT_DIR}/"*) rel_cert="${cert#"${CERT_DIR}/"}" ;; *) return 1 ;; esac
      case "$key" in "${CERT_DIR}/"*) rel_key="${key#"${CERT_DIR}/"}" ;; *) return 1 ;; esac
      case "/$rel_cert/$rel_key/" in *'/../'*|*'/./'*) return 1 ;; esac
      [ -s "$dir/certs/$rel_cert" ] && [ -s "$dir/certs/$rel_key" ] || return 1
      openssl x509 -in "$dir/certs/$rel_cert" -noout >/dev/null 2>&1 || return 1
      cert_pub="$(openssl x509 -in "$dir/certs/$rel_cert" -pubkey -noout 2>/dev/null)" || return 1
      key_pub="$(openssl pkey -in "$dir/certs/$rel_key" -pubout 2>/dev/null)" || return 1
      [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ] || return 1
    done <<<"$pairs"
  fi
  return 0
}

snapshot_manifest() {
  local dir="$1" f
  (
    cd "$dir" || exit 1
    for f in nodes.json secrets.json config.json settings.json; do
      sha256sum "$f" || exit 1
    done
    while IFS= read -r -d '' f; do
      sha256sum "$f" || exit 1
    done < <(find certs -type f -print0 | sort -z)
  )
}

validate_state_snapshot() {
  local dir="$1" expected
  validate_snapshot_content "$dir" || return 1
  [ -s "$dir/snapshot.sha256" ] && [ ! -L "$dir/snapshot.sha256" ] || return 1
  expected="$(snapshot_manifest "$dir")" || return 1
  [ "$expected" = "$(cat "$dir/snapshot.sha256")" ] || return 1
}

backup_state() {
  local backup_dir tmpdir f src
  backup_dir="${BASE_DIR}/backups/$(date +%Y%m%d-%H%M%S)-$(printf '%04d' $((RANDOM % 10000)))-$$"
  ensure_dir_mode "${BASE_DIR}/backups" 700 || return 1
  tmpdir="$(mktemp -d "${BASE_DIR}/backups/.staging.XXXXXX")" || return 1
  mkdir "$tmpdir/certs" || { rm -rf "$tmpdir"; return 1; }
  local -a sources=("$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE")
  local -a names=(nodes.json secrets.json config.json settings.json)
  local i
  for i in 0 1 2 3; do
    src="${sources[$i]}" f="${names[$i]}"
    if [ ! -f "$src" ] || ! cp "$src" "$tmpdir/$f" || ! chmod 600 "$tmpdir/$f"; then
      rm -rf "$tmpdir"
      return 1
    fi
  done
  if [ -d "$CERT_DIR" ] && ! cp -a "$CERT_DIR/." "$tmpdir/certs/"; then
    rm -rf "$tmpdir"
    return 1
  fi
  if ! validate_snapshot_content "$tmpdir" || ! snapshot_manifest "$tmpdir" >"$tmpdir/snapshot.sha256" || ! validate_state_snapshot "$tmpdir"; then
    print_err "状态或证书快照不完整/无效，已拒绝备份。"
    rm -rf "$tmpdir"
    return 1
  fi
  if ! mv "$tmpdir" "$backup_dir"; then
    rm -rf "$tmpdir"
    return 1
  fi
  local old_backups protected=""
  [ ! -r "$BASE_DIR/.auto-transaction/snapshot-path" ] || IFS= read -r protected <"$BASE_DIR/.auto-transaction/snapshot-path"
  old_backups="$(find "$BASE_DIR/backups" -mindepth 1 -maxdepth 1 ! -name '.staging.*' -type d | sort -r | tail -n +11)"
  while IFS= read -r f; do
    [ -z "$f" ] || [ "$f" = "$protected" ] || rm -rf "$f"
  done <<<"$old_backups"
  printf '%s' "$backup_dir"
}

restore_snapshot() {
  local dir="$1" tmpdir f i
  if ! validate_state_snapshot "$dir"; then
    print_err "快照校验失败，未改动当前状态：${dir:-<空>}"
    return 1
  fi
  tmpdir="$(mktemp -d "$BASE_DIR/.restore.XXXXXX")" || return 1
  if ! cp -a "$dir/certs" "$tmpdir/certs"; then rm -rf "$tmpdir"; return 1; fi
  local -a names=(nodes.json secrets.json config.json settings.json)
  local -a targets=("$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE")
  for i in 0 1 2 3; do
    f="${names[$i]}"
    if ! cp "$dir/$f" "$tmpdir/$f" || ! chmod 600 "$tmpdir/$f"; then rm -rf "$tmpdir"; return 1; fi
  done
  if [ -e "$CERT_DIR" ] && ! mv "$CERT_DIR" "$tmpdir/previous-certs"; then rm -rf "$tmpdir"; return 1; fi
  if ! mv "$tmpdir/certs" "$CERT_DIR"; then
    [ ! -d "$tmpdir/previous-certs" ] || mv "$tmpdir/previous-certs" "$CERT_DIR" || true
    rm -rf "$tmpdir"
    return 1
  fi
  for i in 0 1 2 3; do
    if ! mv "$tmpdir/${names[$i]}" "${targets[$i]}"; then rm -rf "$tmpdir"; return 1; fi
  done
  rm -rf "$tmpdir"
  print_ok "已从备份恢复：$dir"
}

restore_latest_backup() {
  local latest
  while IFS= read -r latest; do
    [ -n "$latest" ] || continue
    if validate_state_snapshot "$latest"; then
      restore_snapshot "$latest"
      return $?
    fi
  done < <(find "$BASE_DIR/backups" -mindepth 1 -maxdepth 1 ! -name '.staging.*' -type d 2>/dev/null | sort -r)
  print_err "没有校验通过的状态备份。"
  return 1
}

rotate_log_file() {
  local file="$1"
  local size max_bytes idx

  [ -f "$file" ] || return 1
  size="$(wc -c <"$file" 2>/dev/null | tr -d '[:space:]')"
  [ -n "$size" ] || return 1

  max_bytes=$((LOG_ROTATE_SIZE_MB * 1024 * 1024))
  if [ "$size" -lt "$max_bytes" ]; then
    return 1
  fi

  if [ "${LOG_ROTATE_BACKUPS}" -le 0 ]; then
    : >"$file" || return 1
    chmod 600 "$file" || return 1
    return 0
  fi

  rm -f "${file}.${LOG_ROTATE_BACKUPS}"

  if [ "${LOG_ROTATE_BACKUPS}" -gt 1 ]; then
    idx=$((LOG_ROTATE_BACKUPS - 1))
    while [ "$idx" -ge 1 ]; do
      if [ -f "${file}.${idx}" ]; then
        mv "${file}.${idx}" "${file}.$((idx + 1))" || return 1
      fi
      idx=$((idx - 1))
    done
  fi

  cp "$file" "${file}.1" || return 1
  : >"$file" || return 1
  chmod 600 "$file" "${file}.1" || return 1
  return 0
}
