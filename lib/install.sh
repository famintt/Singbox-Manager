#!/usr/bin/env bash
set -eEuo pipefail

umask 077

detect_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64' ;;
  aarch64 | arm64) printf 'arm64' ;;
  armv7l | armv7) printf 'armv7' ;;
  armv6l | armv6) printf 'armv6' ;;
  *) return 1 ;;
  esac
}

pkg_install() {
  if [ "$#" -eq 0 ]; then
    fatal "未解析出需要安装的依赖包。"
  fi
  if command_exists apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    # 单个第三方源损坏不应阻断整个安装：update 失败仅告警，最终由
    # verify_runtime_prereqs 校验真正缺失的命令。
    apt-get update -y >/dev/null 2>&1 || print_warn "apt-get update 失败，继续尝试安装依赖。"
    apt-get install -y "$@" || {
      apt-get update -y >/dev/null 2>&1 || true
      apt-get install -y "$@"
    }
  elif command_exists dnf; then
    dnf install -y "$@"
  elif command_exists yum; then
    yum install -y "$@"
  elif command_exists apk; then
    apk update >/dev/null 2>&1 || true
    apk add --no-cache "$@"
  elif command_exists pacman; then
    pacman -Sy --noconfirm "$@"
  elif command_exists zypper; then
    zypper --non-interactive install "$@"
  else
    fatal "暂不支持当前包管理器，请手动安装以下依赖：$*"
  fi
}

required_commands() {
  printf '%s\n' timeout stat sort tail dirname mkdir curl tar jq openssl awk sed grep find head mktemp install nohup tr hostname kill rm mv chmod cat cp sha256sum readlink sleep
  if systemd_available; then
    printf '%s\n' systemctl
  else
    printf '%s\n' setpriv
    if openrc_available; then printf '%s\n' rc-service rc-update; fi
  fi
}

deps_present() {
  local cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || return 1
  done < <(required_commands)
  if ! systemd_available && ! setpriv_supports_service_flags; then
    return 1
  fi
  command_exists ss || command_exists netstat || return 1
  return 0
}

ensure_dependencies() {
  # 依赖齐全时跳过包管理器（避免每次菜单操作都全量刷新软件源索引）
  if ! deps_present; then
    local packages=()
    if command_exists apt-get; then
      packages=(ca-certificates curl tar jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists dnf || command_exists yum; then
      packages=(ca-certificates curl tar jq openssl procps-ng iproute util-linux findutils grep sed gawk coreutils)
    elif command_exists apk; then
      packages=(ca-certificates curl tar jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils gcompat)
    elif command_exists pacman; then
      packages=(ca-certificates curl tar jq openssl procps-ng iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists zypper; then
      packages=(ca-certificates curl tar jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    fi

    pkg_install "${packages[@]}" || return 1
    # 安装 util-linux 后清掉旧 BusyBox setpriv 的路径缓存，让新命令生效。
    hash -r 2>/dev/null || true
  elif command_exists apk && ! apk info -e gcompat >/dev/null 2>&1; then
    pkg_install gcompat || return 1
  fi
  verify_runtime_prereqs
}

verify_runtime_prereqs() {
  local missing=() cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || missing+=("${cmd}")
  done < <(required_commands)

  if ! systemd_available && command_exists setpriv && ! setpriv_supports_service_flags; then
    missing+=("setpriv(util-linux)")
  fi
  if ! command_exists ss && ! command_exists netstat; then
    missing+=("ss/netstat")
  fi
  if command_exists apk && ! apk info -e gcompat >/dev/null 2>&1; then
    print_err 'Alpine 缺少 sing-box 运行时依赖 gcompat，请执行 apk add --no-cache gcompat。'
    return 1
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    fatal "缺少必要命令：${missing[*]}"
  fi
}

ensure_binary_runs() {
  local binary="$1"
  local label="$2"
  shift 2

  if run_bounded "$binary" "$@" >/dev/null 2>&1; then
    return 0
  fi

  if command_exists apk; then
    print_info "检测到 Alpine，正在安装 gcompat 兼容层"
    apk update >/dev/null 2>&1 || true
    apk add --no-cache gcompat >/dev/null 2>&1
  fi

  if ! run_bounded "$binary" "$@" >/dev/null 2>&1; then
    print_err "${label} 候选文件在当前系统无法运行。"
    return 1
  fi
}

sync_project_assets_from_source() {
  if [ -z "${SOURCE_ROOT}" ]; then
    return 0
  fi

  init_storage || return 1
  install -d -m 700 "${LIB_DIR}" "${BASE_DIR}" || return 1
  # 原子替换入口：源码目录直接执行时，sync 会覆盖正在运行的 sbm 自身
  install_atomic "${SOURCE_ROOT}/sb.sh" "${INSTALL_BIN}" 0755 || return 1
  for lib_file in "${SOURCE_ROOT}"/lib/*.sh; do
    install_atomic "$lib_file" "${LIB_DIR}/$(basename "$lib_file")" 0644 || return 1
  done
  install_atomic "${SOURCE_ROOT}/metadata/upstream.env" "${UPSTREAM_ENV}" 0644 || return 1
  install_atomic "${SOURCE_ROOT}/scripts/watchdog.sh" "${WATCHDOG_TARGET}" 0755 || return 1
  sanitize_permissions
}

# 文件逐项原子写入并非整代原子切换；持锁、完整快照和持久 ready 共同保护恢复。
script_update_copy_path() {
  local src="$1" dst="$2" item name tmp
  if [ -d "$src" ] && [ ! -L "$src" ]; then
    if [ -L "$dst" ] || { [ -e "$dst" ] && [ ! -d "$dst" ]; }; then
      rm -rf -- "$dst" || return 1
    fi
    mkdir -p -- "$dst" || return 1
    for item in "$src"/* "$src"/.[!.]* "$src"/..?*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      script_update_copy_path "$item" "$dst/${item##*/}" || return 1
    done
    # 精确恢复目录，移除新版本新增的模块，而非只覆盖旧文件。
    for item in "$dst"/* "$dst"/.[!.]* "$dst"/..?*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      name="${item##*/}"
      if [ ! -e "$src/$name" ] && [ ! -L "$src/$name" ]; then
        rm -rf -- "$item" || return 1
      fi
    done
    chmod "$(stat -c %a "$src")" "$dst" || return 1
  else
    mkdir -p -- "$(dirname "$dst")" || return 1
    tmp="${dst}.restore.${BASHPID}"
    rm -rf -- "$tmp" || return 1
    cp -a -- "$src" "$tmp" || return 1
    if [ -d "$dst" ] && [ ! -L "$dst" ]; then rm -rf -- "$dst" || return 1; fi
    mv -f -- "$tmp" "$dst" || return 1
  fi
}

begin_script_update_transaction() {
  local txn="${BASE_DIR}/.script-update" key path fn failed=0
  [ ! -e "$txn/ready" ] || { print_err "存在未恢复的脚本事务：$txn"; return 1; }
  # 没有 ready 的目录不曾触及正式文件，可以安全丢弃后重新快照。
  rm -rf -- "$txn" || return 1
  install -d -m 700 "$txn/backup" || return 1
  while IFS=$'\t' read -r key path; do
    case "$path" in '' | / | *$'\t'* | *$'\n'*) failed=1; break ;; esac
    if [ -e "$path" ] || [ -L "$path" ]; then
      cp -a -- "$path" "$txn/backup/$key" && : >"$txn/backup/$key.present" || { failed=1; break; }
    else
      : >"$txn/backup/$key.absent" || { failed=1; break; }
    fi
    printf '%s\t%s\n' "$key" "$path" >>"$txn/paths.tsv" || { failed=1; break; }
  done <<EOF
lib	${LIB_DIR}
upstream	${UPSTREAM_ENV}
watchdog	${WATCHDOG_TARGET:-${WATCHDOG_PATH:-${BASE_DIR}/watchdog.sh}}
entry	${INSTALL_BIN}
mtp	${MTP_BIN_PATH:-${MTP_BIN:-/usr/local/bin/mtp}}
nodes	${NODES_FILE:-${BASE_DIR}/nodes.json}
config	${CONFIG_FILE:-${BASE_DIR}/config.json}
settings	${SETTING_FILE:-${BASE_DIR}/settings.json}
secrets	${SECRETS_FILE:-${BASE_DIR}/secrets.json}
certs	${CERT_DIR:-${BASE_DIR}/certs}
core	${SINGBOX_BIN:-/usr/local/bin/sing-box}
cloudflared	${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}
systemd-service	${SYSTEMD_SERVICE_FILE:-/etc/systemd/system/singbox-manager.service}
systemd-watchdog	${SYSTEMD_WATCHDOG_SERVICE_FILE:-/etc/systemd/system/singbox-manager-watchdog.service}
systemd-timer	${SYSTEMD_WATCHDOG_TIMER_FILE:-/etc/systemd/system/singbox-manager-watchdog.timer}
openrc-service	${OPENRC_SERVICE_FILE:-/etc/init.d/singbox-manager}
EOF
  if [ "$failed" = 0 ] && declare -F capture_service_runtime_state >/dev/null 2>&1; then
    capture_service_runtime_state "$txn" && : >"$txn/runtime-managed" || failed=1
  fi
  if [ "$failed" = 0 ]; then
    if [ -f "$txn/runtime-managed" ]; then
      tar -cf "$txn/snapshot.tar" -C "$txn" backup paths.tsv runtime-managed service-active argo-active-tags || failed=1
    else
      tar -cf "$txn/snapshot.tar" -C "$txn" backup paths.tsv || failed=1
    fi
    sha256_file "$txn/snapshot.tar" >"$txn/snapshot.sha256" || failed=1
    sha256_matches "$txn/snapshot.tar" "$(cat "$txn/snapshot.sha256")" || failed=1
  fi
  if [ "$failed" != 0 ]; then
    rm -rf -- "$txn"
    print_err "完整快照失败，正式文件未改动。"
    return 1
  fi
  # 旧库可能没有恢复接口，持久保存本次恢复所需的全部函数。
  : >"$txn/recovery-functions.sh" || return 1
  for fn in script_update_copy_path rollback_script_update recover_script_update_transaction commit_script_update_transaction sha256_file sha256_matches command_exists print_ok print_warn print_err print_info fatal lock_process_identity lock_fallback_owner_alive try_acquire_fallback_lock reclaim_dead_fallback_lock try_acquire_lock acquire_lock lock_owned_by_self release_lock service_is_running argo_node_is_running capture_service_runtime_state restore_service_runtime_state; do
    if declare -F "$fn" >/dev/null 2>&1; then
      declare -f "$fn" >>"$txn/recovery-functions.sh" || return 1
    fi
  done
  # 独立安装器也能恢复运行期事务；仅持久化路径、服务名与公共默认值。
  : >"$txn/recovery-context.sh" || return 1
  for fn in PROJECT_NAME SCRIPT_VERSION BASE_DIR LIB_DIR INSTALL_BIN MTP_BIN MTP_BIN_PATH WATCHDOG_TARGET WATCHDOG_PATH UPSTREAM_ENV CONFIG_FILE NODES_FILE SECRETS_FILE SETTING_FILE CERT_DIR LOG_DIR RUNTIME_DIR PID_FILE SINGBOX_BIN CLOUDFLARED_BIN SERVICE_NAME WATCHDOG_SERVICE_NAME WATCHDOG_TIMER_NAME SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE DEFAULT_CDN_DOMAIN DEFAULT_REALITY_SERVER DEFAULT_TLS_SERVER COLOR_GREEN COLOR_YELLOW COLOR_RED COLOR_BLUE COLOR_RESET COLOR_NUM_HL LOCK_FILE LOCK_TIMEOUT LOG_ROTATE_SIZE_MB LOG_ROTATE_BACKUPS PUBLIC_IP_CACHE HAS_PUBLIC_IPV4 NODE_META CERT_FP_CACHE _METADATA_PORTS _SYSTEM_PORTS _NET_TUNE_APPLIED; do
    if declare -p "$fn" >/dev/null 2>&1; then
      declare -p "$fn" >>"$txn/recovery-context.sh" || return 1
    fi
  done
  # 启动恢复会在解包前加载旧库，单独校验实际将 source 的文件。
  (
    cd "$txn" || exit 1
    sha256sum recovery-functions.sh recovery-context.sh || exit 1
    if [ -d backup/lib ]; then
      find backup/lib -type f -exec sha256sum {} + || exit 1
    fi
  ) >"$txn/boot.sha256" || return 1
  (cd "$txn" && sha256sum -c boot.sha256 >/dev/null) || return 1
  # ready 是持久提交边界；其前无正式写入，其后所有失败都必须恢复。
  printf '1\n' >"$txn/ready" || return 1
  _INSTALL_ROLLBACK_DIR="$txn"
  _INSTALL_TRANSACTION_OWNER="${BASHPID}"
}

rollback_script_update() {
  local txn="${1:-${_INSTALL_ROLLBACK_DIR:-${BASE_DIR}/.script-update}}" key path restore tag failed=0
  [ -f "$txn/ready" ] || return 0
  if ! sha256_matches "$txn/snapshot.tar" "$(cat "$txn/snapshot.sha256" 2>/dev/null)"; then
    print_err "脚本事务快照损坏，保留恢复目录：$txn"
    return 1
  fi
  restore="$(mktemp -d "$txn/.restore.XXXXXX")" || return 1
  if ! tar -xpf "$txn/snapshot.tar" -C "$restore"; then rm -rf -- "$restore"; return 1; fi
  if [ -f "$txn/runtime-managed" ]; then
    while IFS= read -r tag; do
      [ -n "$tag" ] || continue
      stop_argo_node "$tag" || failed=1
    done < <(iter_node_tags)
  fi
  while IFS=$'\t' read -r key path; do
    case "$key" in lib | upstream | watchdog | entry | mtp | nodes | config | settings | secrets | certs | core | cloudflared | systemd-service | systemd-watchdog | systemd-timer | openrc-service) ;; *) failed=1; break ;; esac
    case "$path" in '' | /) failed=1; break ;; esac
    if [ -f "$restore/backup/$key.present" ]; then
      script_update_copy_path "$restore/backup/$key" "$path" || failed=1
    elif [ -f "$restore/backup/$key.absent" ]; then
      rm -rf -- "$path" || failed=1
    else
      failed=1
    fi
  done <"$restore/paths.tsv"
  if [ "$failed" = 0 ] && [ -f "$restore/runtime-managed" ]; then
    restore_service_runtime_state "$restore" || failed=1
  fi
  rm -rf -- "$restore"
  if [ "$failed" != 0 ]; then
    print_err "脚本文件或运行状态恢复失败；快照保留于 $txn，可下次启动重试。"
    return 1
  fi
  rm -rf -- "$txn" || return 1
  _INSTALL_ROLLBACK_DIR=""
  _INSTALL_TRANSACTION_OWNER=""
  print_warn "已恢复更新前的项目文件与原活动状态。"
}

recover_script_update_transaction() {
  local txn="${BASE_DIR}/.script-update"
  [ -f "$txn/ready" ] || return 0
  _INSTALL_ROLLBACK_DIR="$txn"
  _INSTALL_TRANSACTION_OWNER="${BASHPID}"
  print_warn "检测到未提交的脚本事务，先恢复旧版本。"
  rollback_script_update "$txn"
}

commit_script_update_transaction() {
  local txn="${_INSTALL_ROLLBACK_DIR:-}"
  [ -n "$txn" ] && [ -f "$txn/ready" ] || return 1
  # 删除 ready 即提交；清理失败只留下可安全删除的旧快照，不能再触发回滚。
  rm -f -- "$txn/ready" || return 1
  _INSTALL_ROLLBACK_DIR=""
  _INSTALL_TRANSACTION_OWNER=""
  rm -rf -- "$txn" || print_warn "旧脚本快照清理失败：$txn"
}

validate_project_archive() {
  local archive="$1"
  tar -tzf "$archive" | awk '/^\// || /(^|\/)\.\.(\/|$)/ {bad=1} END {exit bad}' || return 1
  # 发行包只允许目录和普通文件，拒绝链接/设备等可逃逸条目。
  tar -tvzf "$archive" | awk 'substr($0,1,1)!="-" && substr($0,1,1)!="d" {bad=1} END {exit bad}'
}

validate_project_generation() {
  local root="$1" tag="$2" file version module
  [ -d "$root/lib" ] && [ ! -L "$root/lib" ] && [ -f "$root/metadata/upstream.env" ] || return 1
  for module in env io fmt storage dependency settings network cert render links node-add node-spec node-auto node-cmd argo resources tune service sub sub-report install menu cli-add cli; do
    [ -f "$root/lib/$module.sh" ] && [ ! -L "$root/lib/$module.sh" ] || return 1
  done
  for file in "$root/sb.sh" "$root/mtp.sh" "$root/scripts/watchdog.sh" "$root/metadata/upstream.env" "$root"/lib/*.sh; do
    [ -f "$file" ] && [ ! -L "$file" ] && bash -n "$file" || return 1
  done
  for file in "$root/sb.sh" "$root/mtp.sh"; do
    version="$(sed -n 's/^SCRIPT_VERSION="\([0-9.]*\)"$/\1/p' "$file" | head -n 1)"
    [ "$version" = "${tag#v}" ] || return 1
  done
  [ "$(tr -d '\r\n' <"$root/VERSION")" = "$tag" ] || return 1
  # 项目文件更新不得隐式升级内核。
  grep -qx 'SINGBOX_VERSION="v1.14.0"' "$root/metadata/upstream.env" || return 1
  if [ -x "${SINGBOX_BIN:-}" ] && [ -f "${CONFIG_FILE:-}" ]; then
    run_bounded "${SINGBOX_BIN}" check -c "${CONFIG_FILE}" >/dev/null 2>&1 || return 1
  fi
}

install_project_generation() {
  local root="$1" file
  install -d -m 700 "$LIB_DIR" "$BASE_DIR" || return 1
  # 旧入口也会先 source env：先部署可自行恢复的 loader，再部署新入口。
  # 这两次原子写间若被 KILL，旧入口仍会经新 env 恢复完整旧代。
  install_atomic "$root/lib/env.sh" "$LIB_DIR/env.sh" 0644 || return 1
  install_atomic "$root/sb.sh" "$INSTALL_BIN" 0755 || return 1
  for file in "$root"/lib/*.sh; do
    [ "${file##*/}" != env.sh ] || continue
    install_atomic "$file" "$LIB_DIR/${file##*/}" 0644 || return 1
  done
  install_atomic "$root/metadata/upstream.env" "$UPSTREAM_ENV" 0644 || return 1
  install_atomic "$root/scripts/watchdog.sh" "${WATCHDOG_TARGET:-${WATCHDOG_PATH:-${BASE_DIR}/watchdog.sh}}" 0755 || return 1
  install_atomic "$root/mtp.sh" "${MTP_BIN_PATH:-${MTP_BIN:-/usr/local/bin/mtp}}" 0755 || return 1
  declare -F dependency_record_binary >/dev/null 2>&1 && dependency_record_binary mtp "${MTP_BIN_PATH:-${MTP_BIN:-/usr/local/bin/mtp}}" || true
  # 删除候选版本不再提供的旧模块，失败同样回滚。
  for file in "$LIB_DIR"/*.sh; do
    [ -e "$file" ] || continue
    [ -f "$root/lib/${file##*/}" ] || rm -f -- "$file" || return 1
  done
}

install_release_bundle() {
  local tag="$1"
  local bundle_url checksums_url install_url bundle_name tmpdir bundle_file checksums_file installer_file expected root_dir

  tmpdir="$(mktemp -d)"
  bundle_name="singbox-manager-${tag}.tar.gz"
  bundle_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/${bundle_name}"
  checksums_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/checksums.txt"
  install_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/install.sh"
  bundle_file="${tmpdir}/${bundle_name}"
  checksums_file="${tmpdir}/checksums.txt"
  installer_file="${tmpdir}/install.sh"

  if ! download_file "${checksums_url}" "${checksums_file}"; then
    # 兼容历史 Release 未上传 checksums.txt 的情况：回退从同 tag 的 install.sh
    # 读取 PACKAGE_SHA256（发布包摘要始终内嵌在安装器里），避免 sbm update 永久 404。
    print_warn "checksums.txt 不可用，尝试从 install.sh 读取发布包校验值。"
    if ! download_file "${install_url}" "${installer_file}"; then
      rm -rf "${tmpdir}"
      print_err "下载 checksums.txt / install.sh 均失败，无法更新。"
      return 1
    fi
    expected="$(grep -m1 '^PACKAGE_SHA256=' "${installer_file}" 2>/dev/null | grep -o '[a-f0-9]\{64\}' || true)"
  else
    # 兼容 GNU sha256sum 二进制模式输出（文件名带 * 前缀）与 CRLF
    expected="$(awk -v file="${bundle_name}" '{ sub(/\r$/, "", $2); sub(/^\*/, "", $2); if ($2 == file) print $1 }' "${checksums_file}")"
  fi
  if ! download_file "${bundle_url}" "${bundle_file}"; then
    rm -rf "${tmpdir}"
    print_err "下载 ${bundle_name} 失败。"
    return 1
  fi
  if [ -z "${expected}" ]; then
    rm -rf "${tmpdir}"
    print_err "未找到 ${bundle_name} 的校验值，已取消更新。"
    return 1
  fi
  if ! sha256_matches "${bundle_file}" "${expected}"; then
    rm -rf "${tmpdir}"
    print_err "发布包 SHA256 校验失败，已取消更新。"
    return 1
  fi

  if ! validate_project_archive "$bundle_file" || ! tar -xzf "${bundle_file}" -C "${tmpdir}"; then rm -rf "${tmpdir}"; return 1; fi
  root_dir="$(find "${tmpdir}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [ -z "${root_dir}" ]; then
    rm -rf "${tmpdir}"
    print_err "发布包结构异常：未找到根目录。"
    return 1
  fi

  if ! validate_project_generation "$root_dir" "$tag"; then
    rm -rf "$tmpdir"
    print_err "发布包结构、版本、语法或现有配置预检失败，未改动正式文件。"
    return 1
  fi
  if ! begin_script_update_transaction; then rm -rf "$tmpdir"; return 1; fi
  if ! install_project_generation "$root_dir"; then
    print_err "项目文件写入失败，正在恢复完整快照..."
    rollback_script_update || print_err "自动恢复失败，请保留事务目录并重试。"
    rm -rf "$tmpdir"
    return 1
  fi
  rm -rf "$tmpdir"
  # 调用方完成运行状态与健康校验后才能提交。
}

install_singbox_core() {
  local arch asset tmpdir archive binary expected version
  local -a urls=()
  arch="$(detect_arch)" || return 1
  asset="${SINGBOX_ASSET[$arch]:-}"
  expected="${SINGBOX_SHA256[$arch]:-}"
  [ -n "$asset" ] && [ -n "$expected" ] || return 1
  urls+=("https://github.com/SagerNet/sing-box/releases/download/${SINGBOX_VERSION}/$asset")
  [ -z "${SINGBOX_MIRROR_BASE:-}" ] || urls+=("${SINGBOX_MIRROR_BASE}/$asset")
  tmpdir="$(mktemp -d)" || return 1
  archive="$tmpdir/$asset"
  if ! download_file_multi "$archive" "${urls[@]}" || ! sha256_matches "$archive" "$expected" || ! validate_project_archive "$archive" || ! tar -xzf "$archive" -C "$tmpdir"; then
    rm -rf "$tmpdir"
    print_err "sing-box 下载、摘要或解包校验失败。"
    return 1
  fi
  binary="$(find "$tmpdir" -type f -name sing-box | head -n 1)"
  if [ -z "$binary" ] || ! chmod 0755 "$binary" || ! ensure_binary_runs "$binary" sing-box version; then
    rm -rf "$tmpdir"
    return 1
  fi
  version="$(run_bounded "$binary" version 2>/dev/null | sed -n 's/^sing-box version \([^ ]*\).*$/\1/p' | head -n 1)"
  if [ "$version" != "${SINGBOX_VERSION_PLAIN}" ] || { [ -s "${CONFIG_FILE}" ] && ! run_bounded "$binary" check -c "${CONFIG_FILE}" >/dev/null 2>&1; }; then
    rm -rf "$tmpdir"
    print_err "sing-box 候选版本或现有配置检查失败，旧二进制未改动。"
    return 1
  fi
  if ! install_atomic "$binary" "$SINGBOX_BIN" 0755; then rm -rf "$tmpdir"; return 1; fi
  rm -rf "$tmpdir"
  declare -F dependency_record_binary >/dev/null 2>&1 && dependency_record_binary core "$SINGBOX_BIN" || true
  print_ok "sing-box 已安装到 $SINGBOX_BIN"
}

cloudflared_runtime_version_ok() {
  local file="$1"
  local expected="$2"
  local actual output
  chmod 0755 "${file}" 2>/dev/null || return 1
  local deadline="${CLOUDFLARED_RUNTIME_TIMEOUT:-20}"
  [[ "$deadline" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$deadline" -le 120 ] || return 1
  command_exists timeout || { print_err 'timeout is required for candidate checks.'; return 1; }
  output="$(timeout -k 2 "$deadline" "${file}" version 2>/dev/null)" || return 1
  actual="$(printf '%s\n' "$output" | sed -n 's/^cloudflared version \([0-9][0-9][0-9][0-9]\.[0-9][0-9]*\.[0-9][0-9]*\).*$/\1/p' | head -n 1)"
  [ "${actual}" = "${expected}" ]
}

# 尝试安装单个 cloudflared 版本；失败只返回 1，由调用方决定回退，绝不中途退出。
install_cloudflared_candidate() {
  local version="$1" expected="$2" verify_mode="$3" asset="$4" tmpfile arch digest
  local -a urls=("https://github.com/cloudflare/cloudflared/releases/download/$version/$asset")
  case "$verify_mode" in
    tofu)
      [ "${CLOUDFLARED_ALLOW_TOFU:-0}" = 1 ] || { print_err "cloudflared 新版本尚无可信摘要，且 CLOUDFLARED_ALLOW_TOFU=0。"; return 1; }
      ;;
    pin|latest|sha256)
      [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || { print_err "cloudflared 必须提供可信 SHA256（模式 ${verify_mode}）。"; return 1; }
      ;;
    *)
      print_err "cloudflared 未知校验模式：${verify_mode}。"
      return 1
      ;;
  esac
  [ -z "${CLOUDFLARED_MIRROR_BASE:-}" ] || urls+=("${CLOUDFLARED_MIRROR_BASE}/$asset")
  tmpfile="$(mktemp)" || return 1
  if ! download_file_multi "$tmpfile" "${urls[@]}"; then
    rm -f "$tmpfile"
    print_err "cloudflared 候选下载失败；旧文件未改动。"
    return 1
  fi
  if [ "$verify_mode" = tofu ]; then
    digest="$(sha256_file "$tmpfile" 2>/dev/null || true)"
    [[ "$digest" =~ ^[a-fA-F0-9]{64}$ ]] || { rm -f "$tmpfile"; print_err "无法计算 cloudflared 摘要；旧文件未改动。"; return 1; }
  elif ! sha256_matches "$tmpfile" "${expected,,}"; then
    rm -f "$tmpfile"
    print_err "cloudflared 候选摘要校验失败；旧文件未改动。"
    return 1
  fi
  if ! cloudflared_runtime_version_ok "$tmpfile" "$version"; then
    rm -f "$tmpfile"
    print_err "cloudflared 候选可执行性或版本检查失败；旧文件未改动。"
    return 1
  fi
  if [ "$verify_mode" = tofu ]; then
    arch="$(detect_arch)" || { rm -f "$tmpfile"; return 1; }
    if ! cloudflared_record_digest "$version" "$arch" "${digest,,}"; then
      rm -f "$tmpfile"
      print_err "无法写入 cloudflared 摘要缓存；旧文件未改动。"
      return 1
    fi
    print_warn "已记录 cloudflared ${version}（${arch}）的 SHA256：${digest,,}"
  fi
  if ! install_atomic "$tmpfile" "$CLOUDFLARED_BIN" 0755; then rm -f "$tmpfile"; return 1; fi
  rm -f "$tmpfile"
  print_ok "cloudflared 已安装到 $CLOUDFLARED_BIN（$version，SHA256）"
}

# 输出以 | 分隔的三段：<version>|<digest|空>|<pin|latest|tofu>。
# 必须用非空白分隔符：TAB 属于 IFS 空白，连续两个 TAB 会像空格一样被折叠，空摘要仍会被吞掉。
# 网络失败、无缓存摘要时都给出确定的回退路径，绝不裸装未校验二进制。
cloudflared_resolve_target() {
  local arch="$1" asset="$2" version expected latest cached
  version="${CLOUDFLARED_VERSION:-${CLOUDFLARED_FALLBACK_VERSION:-}}"
  expected="${CLOUDFLARED_SHA256_OVERRIDE:-}"
  if [ -z "$expected" ] && declare -p CLOUDFLARED_SHA256 >/dev/null 2>&1; then
    expected="${CLOUDFLARED_SHA256[$arch]:-}"
  fi
  case "${CLOUDFLARED_CHANNEL:-pin}" in
    pin|latest) ;;
    *) print_err 'Invalid cloudflared channel.'; return 1 ;;
  esac
  if [ "${CLOUDFLARED_CHANNEL:-pin}" != "latest" ]; then
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  latest="$(cloudflared_latest_tag 2>/dev/null || true)"
  if [ -z "$latest" ]; then
    print_warn "无法获取 cloudflared 最新版本（网络不可用），使用固定版本 ${version}。"
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  if [ "$latest" = "$version" ]; then
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  cached="$(cloudflared_cached_digest "$latest" "$arch" 2>/dev/null || true)"
  if [ -n "$cached" ]; then
    printf '%s|%s|latest\n' "$latest" "$cached"
    return 0
  fi
  if [ "${CLOUDFLARED_ALLOW_TOFU:-0}" != "1" ]; then
    print_warn "cloudflared ${latest} 尚无可信摘要，且 CLOUDFLARED_ALLOW_TOFU 未开启，继续使用固定版本 ${version}。"
    printf '%s|%s|pin\n' "$version" "$expected"
    return 0
  fi
  printf '%s|%s|tofu\n' "$latest" ""
}

install_cloudflared_bin() {
  local arch asset version expected mode
  arch="$(detect_arch)" || return 1
  asset="${CLOUDFLARED_ASSET[$arch]:-}"
  [ -n "$asset" ] || return 1
  local resolved rc
  resolved="$(cloudflared_resolve_target "$arch" "$asset")"; rc=$?
  [ "$rc" -eq 0 ] || { print_err "cloudflared 版本解析失败（通道或网络异常）。"; return 1; }
  IFS='|' read -r version expected mode <<<"$resolved"
  [ -n "$mode" ] || { print_err "cloudflared 通道解析缺少模式字段（内部错误）。"; return 1; }
  [[ "$version" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || return 1
  case "$mode" in
    latest)
      print_info "cloudflared 跟随最新版：${version}（摘要取自本地 pin 缓存）"
      ;;
    tofu)
      print_warn "cloudflared 新版本 ${version} 首次出现：官方不提供校验文件，安装后记录其 SHA256，后续安装强制校验。"
      ;;
    *)
      ;;
  esac
  install_cloudflared_candidate "$version" "$expected" "$mode" "$asset"
}

install_core_apply() {
  sync_project_assets_from_source || return 1
  install_singbox_core || return 1
  if argo_required; then install_cloudflared_bin || return 1; fi
  ensure_low_memory_guard || return 1
  render_config || return 1
  if systemd_available; then
    create_systemd_units || return 1
  elif openrc_available; then
    create_openrc_units && create_cron_watchdog || return 1
  else
    create_cron_watchdog || return 1
  fi
  start_service && restart_all_argo_nodes && sanitize_permissions
}

install_core() {
  acquire_lock || return 1
  ensure_dependencies || { release_lock; return 1; }
  init_storage || { release_lock; return 1; }
  write_update_stage core_pending "v${SCRIPT_VERSION}" || { release_lock; return 1; }
  recover_script_update_transaction || { release_lock; return 1; }
  begin_script_update_transaction || { release_lock; return 1; }
  if ! install_core_apply || ! commit_script_update_transaction; then
    rollback_script_update || print_err "安装恢复未完成，已保留快照。"
    release_lock
    return 1
  fi
  apply_network_tune || print_warn "服务已安装，但系统调优失败。"
  rm -f -- "${BASE_DIR}/.update-stage" || { release_lock; return 1; }
  release_lock
}

# A receipt is data, never shell code. It survives code commits and core rollbacks.
write_update_stage() {
  local stage="$1" version="$2" tmp
  case "$stage" in code_pending|code_committed_core_pending|core_pending) ;; *) return 1 ;; esac
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  tmp="$(mktemp "${BASE_DIR}/.update-stage.XXXXXX")" || return 1
  if ! printf 'stage=%s\nversion=%s\ntime=%s\n' "$stage" "$version" "$(date -u +%FT%TZ)" >"$tmp" ||
     ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "${BASE_DIR}/.update-stage"; then
    rm -f -- "$tmp"; return 1
  fi
}

read_update_stage() {
  local file="${BASE_DIR}/.update-stage" stage version
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  stage="$(sed -n 's/^stage=//p' "$file")" || return 1
  version="$(sed -n 's/^version=//p' "$file")" || return 1
  case "$stage" in code_pending|code_committed_core_pending|core_pending) ;; *) return 1 ;; esac
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s|%s\n' "$stage" "$version"
}

update_script() {
  local latest_tag="${1:-${SBM_UPDATE_VERSION:-}}"
  # 无显式版本时跟随公开 Release 网页重定向发现 tag（无需 git），
  # 失败再回退 git 协议；绝不调用 GitHub REST/GraphQL API。
  if [ -z "$latest_tag" ]; then
    latest_tag="$(latest_release_tag 2>/dev/null || true)"
  fi
  if ! [[ "$latest_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    print_err "无法获取合法目标版本，请设置 SBM_UPDATE_VERSION=vX.Y.Z。"
    return 1
  fi
  acquire_lock || return 1
  if ! recover_script_update_transaction || ! install_release_bundle "$latest_tag"; then
    release_lock
    print_err "项目更新失败，请检查上方恢复结果。"
    return 1
  fi
  # 文件安装成功不等于服务可用：恢复原活动状态并传播所有必需健康检查失败。
  if ! restore_service_runtime_state "$_INSTALL_ROLLBACK_DIR"; then
    print_err "更新后服务或隧道健康校验失败，正在回滚。"
    rollback_script_update || print_err "旧文件/运行状态恢复失败，已保留快照。"
    release_lock
    return 1
  fi
  if ! commit_script_update_transaction; then
    rollback_script_update || true
    release_lock
    return 1
  fi
  ensure_sub || print_warn "项目已更新，但订阅刷新失败。"
  release_lock
  print_ok "项目文件已更新到 $latest_tag"
  return 0
}

# 菜单 1：先更新项目文件（有新版本时），再用新代码安装/更新组件并重渲染配置。
# install_core 只会按“当前进程内存里的代码”渲染配置，因此代码更新后必须换进程执行。
latest_release_tag() {
  local resolved refs
  # 最新发布 tag：跟随公开 releases/latest 网页重定向（无需 git），
  # 失败再回退 git 协议；只读公开重定向，不调用 GitHub APIs。
  if command_exists curl; then
    resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 \
      -o /dev/null -w '%{url_effective}' \
      "https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null || true)"
    if [[ "$resolved" =~ ^https://github\.com/${REPO_OWNER}/${REPO_NAME}/releases/tag/(v[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  fi
  command_exists git || return 1
  refs="$(git ls-remote --tags --refs "https://github.com/${REPO_OWNER}/${REPO_NAME}.git" 2>/dev/null)" || return 1
  printf '%s\n' "$refs" |
    sed -n 's@.*refs/tags/\(v[0-9]*\.[0-9]*\.[0-9]*\)$@\1@p' | sort -V | tail -n 1
}

update_all() {
  local latest="" cli="" receipt stage target
  cli="$(command -v sbm 2>/dev/null || true)"
  [ -n "$cli" ] || cli="/usr/local/bin/sbm"
  if [ -f "${BASE_DIR}/.update-stage" ]; then
    receipt="$(read_update_stage)" || { print_err "升级回执无效，请检查 .update-stage。"; return 1; }
    IFS='|' read -r stage target <<<"$receipt"
    if [ "$stage" != code_pending ] || [ "$target" = "v${SCRIPT_VERSION}" ]; then
      print_warn "检测到未完成的组件升级，继续当前已安装代码的组件阶段。"
      install_core || return 1
      return 0
    fi
    latest="$target"
  fi
  [ -n "$latest" ] || latest="$(latest_release_tag 2>/dev/null || true)"
  if [ -n "$latest" ] && [ "$latest" != "v${SCRIPT_VERSION}" ]; then
    print_info "发现项目新版本 ${latest}（当前 v${SCRIPT_VERSION}），先更新项目文件…"
    acquire_lock || return 1
    write_update_stage code_pending "$latest" || { release_lock; return 1; }
    release_lock
    # 子 shell 隔离：update_script 失败路径会直接退出，不应带走菜单。
    if ( update_script "$latest" ); then
      acquire_lock || return 1
      write_update_stage code_committed_core_pending "$latest" || { release_lock; return 1; }
      release_lock
      print_ok "项目文件已更新到 ${latest}，重新载入后继续安装组件…"
      if ! MANAGER_CHAIN_UPDATE=1 "$cli" core; then
        print_err "组件安装未完成；代码已是 ${latest}，请重新执行 sbm 后选择 1 继续。"
        return 1
      fi
      exec "$cli"
    fi
    print_warn "项目文件更新失败，改用当前版本继续安装组件。"
  fi
  install_core
}

# ---- 卸载前置校验 ---------------------------------------------------------
# 删除前把每个待删路径钉死到字面量预期值，并排除符号链接、非 root 属主、
# 可写祖先与挂载点。路径被改写、单元被顶替时拒绝卸载，而不是照删。
uninstall_path_guard() {
  local path="$1" expected="$2" owner="${3:-root}" part="" component mode
  [ "$path" = "$expected" ] || return 1
  case "$path" in /*) ;; *) return 1 ;; esac
  [ "$path" != / ] || return 1
  local -a components=()
  IFS=/ read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    [ -n "$component" ] || continue
    case "$component" in .|..) return 1 ;; esac
    part="$part/$component"
    [ ! -L "$part" ] || return 1
    [ -e "$part" ] || continue
    [ "$owner" != root ] || [ "$(stat -c %u "$part" 2>/dev/null)" = 0 ] || return 1
    mode="$(stat -c %a "$part" 2>/dev/null)" || return 1
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
    # 组/其他可写会让别人替换目标；粘滞位目录（/tmp）不算。
    if (( (8#$mode & 8#022) != 0 )); then
      (( (8#$mode & 8#1000) != 0 )) || return 1
    fi
  done
  return 0
}

# 目标本身或它的子路径是挂载点时拒绝：rm -rf 会把挂载卷内容清空。
uninstall_no_mounts() {
  local path="$1" mount rest
  [ -n "$path" ] || return 1
  [ -r /proc/self/mountinfo ] || return 0
  while read -r _ _ _ _ mount rest; do
    case "$mount" in "$path"|"$path"/*) return 1 ;; esac
  done </proc/self/mountinfo
  return 0
}

# 单元文件存在时必须是 systemd 真正加载的那一份，且没有 drop-in 覆盖。
uninstall_unit_drift() {
  local file="$1" name state frag drops
  [ -e "$file" ] || return 0
  systemd_available || return 1
  name="${file##*/}"
  state="$(systemctl show -p LoadState --value "$name" 2>/dev/null)" || return 1
  [ "$state" = loaded ] || return 1
  frag="$(systemctl show -p FragmentPath --value "$name" 2>/dev/null)" || return 1
  [ "$frag" = "$file" ] || return 1
  drops="$(systemctl show -p DropInPaths --value "$name" 2>/dev/null)" || return 1
  [ -z "$drops" ] || return 1
  return 0
}

# ---- legacy Otter retirement ------------------------------------------------
# The archive lives outside BASE_DIR so uninstall preserves recovery material.
otter_retirement_archive_dir() {
  printf '%s' "${OTTER_RETIRE_ARCHIVE_DIR:-/var/backups/singbox-manager}/legacy-otter-v1"
}

otter_systemd_artifacts_present() {
  local file dir="${OTTER_SYSTEMD_DIR:-/etc/systemd/system}"
  for file in "$dir"/otter-*.service "$dir"/otter-*.service.d "$dir"/singbox-manager-otter-*.service "$dir"/singbox-manager-otter-*.service.d; do
    if [ -e "$file" ] || [ -L "$file" ]; then return 0; fi
  done
  return 1
}

otter_live_legacy_records_present() {
  if [ -e "$BASE_DIR/otter" ] || [ -L "$BASE_DIR/otter" ]; then return 0; fi
  if [ -f "$NODES_FILE" ] && jq -e 'any(to_entries[]?; ((if (.value | type) == "object" then (.value.protocol // "") else "" end) | tostring | ascii_downcase) == "otter")' "$NODES_FILE" >/dev/null 2>&1; then return 0; fi
  otter_systemd_artifacts_present
}

otter_archive_manifest() {
  local archive="$1" name
  (cd "$archive" && {
    sha256sum nodes.json secrets.json || exit 1
    for name in otter.tar systemd-units.tar; do
      if [ -e "$name" ]; then sha256sum "$name" || exit 1; fi
    done
  })
}

otter_retirement_archive_verify() {
  local archive="$1" mode name actual
  [ -d "$archive" ] && [ ! -L "$archive" ] || return 1
  [ "$(stat -c %u "$archive" 2>/dev/null)" = "$EUID" ] || return 1
  mode="$(stat -c %a "$archive" 2>/dev/null)" || return 1
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 8#077) == 0 )) || return 1
  for name in ready manifest.sha256 nodes.json secrets.json; do
    [ -f "$archive/$name" ] && [ ! -L "$archive/$name" ] || return 1
  done
  [ "$(cat "$archive/ready" 2>/dev/null)" = legacy-otter-v1 ] || return 1
  for name in otter.tar systemd-units.tar complete; do
    if [ -e "$archive/$name" ] || [ -L "$archive/$name" ]; then
      [ -f "$archive/$name" ] && [ ! -L "$archive/$name" ] || return 1
    fi
  done
  actual="$(otter_archive_manifest "$archive")" || return 1
  [ "$actual" = "$(cat "$archive/manifest.sha256" 2>/dev/null)" ] || return 1
  if [ -f "$archive/complete" ]; then [ "$(cat "$archive/complete")" = legacy-otter-v1 ] || return 1; fi
  return 0
}

otter_retirement_archive_create() {
  local archive="$1" parent staging entry systemd_dir
  local -a names=()
  parent="${archive%/*}"
  if [ -e "$archive" ] || [ -L "$archive" ]; then otter_retirement_archive_verify "$archive"; return $?; fi
  [ -f "$NODES_FILE" ] && [ ! -L "$NODES_FILE" ] && [ -f "$SECRETS_FILE" ] && [ ! -L "$SECRETS_FILE" ] || return 1
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$NODES_FILE" >/dev/null 2>&1 || return 1
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$SECRETS_FILE" >/dev/null 2>&1 || return 1
  uninstall_path_guard "$parent" "$parent" current || return 1
  mkdir -p -- "$parent" && chmod 700 "$parent" || return 1
  [ "$(stat -c %u "$parent" 2>/dev/null)" = "$EUID" ] || return 1
  staging="$(mktemp -d "$parent/.legacy-otter-v1.XXXXXX")" || return 1
  if ! cp -- "$NODES_FILE" "$staging/nodes.json" || ! cp -- "$SECRETS_FILE" "$staging/secrets.json"; then rm -rf -- "$staging"; return 1; fi
  if [ -e "$BASE_DIR/otter" ] || [ -L "$BASE_DIR/otter" ]; then
    if [ ! -d "$BASE_DIR/otter" ] || [ -L "$BASE_DIR/otter" ] || ! uninstall_no_mounts "$BASE_DIR/otter" || ! tar -cf "$staging/otter.tar" -C "$BASE_DIR" otter; then
      rm -rf -- "$staging"; return 1
    fi
  fi
  if otter_systemd_artifacts_present; then
    systemd_dir="${OTTER_SYSTEMD_DIR:-/etc/systemd/system}"
    if [ ! -d "$systemd_dir" ] || [ -L "$systemd_dir" ]; then rm -rf -- "$staging"; return 1; fi
    for entry in "$systemd_dir"/otter-*.service "$systemd_dir"/otter-*.service.d "$systemd_dir"/singbox-manager-otter-*.service "$systemd_dir"/singbox-manager-otter-*.service.d; do
      if [ -e "$entry" ] || [ -L "$entry" ]; then names+=("${entry##*/}"); fi
    done
    if ! tar -cf "$staging/systemd-units.tar" -C "$systemd_dir" -- "${names[@]}"; then rm -rf -- "$staging"; return 1; fi
  fi
  otter_archive_manifest "$staging" >"$staging/manifest.sha256" || { rm -rf -- "$staging"; return 1; }
  printf '%s\n' legacy-otter-v1 >"$staging/ready" || { rm -rf -- "$staging"; return 1; }
  chmod 600 "$staging"/* || { rm -rf -- "$staging"; return 1; }
  otter_retirement_archive_verify "$staging" || { rm -rf -- "$staging"; return 1; }
  mv -- "$staging" "$archive" || { rm -rf -- "$staging"; return 1; }
}

otter_legacy_unit_template() {
  local tag="$1"
  cat <<SBM_LEGACY_OTTER_UNIT
[Unit]
Description=Otter Proxy Server ($tag)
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
ReadWritePaths=$BASE_DIR/otter/$tag
WorkingDirectory=$BASE_DIR/otter/$tag
ExecStart=$BASE_DIR/otter/bin/otter-server run --config $BASE_DIR/otter/$tag/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
SBM_LEGACY_OTTER_UNIT
}

otter_unit_template_matches() {
  local file="$1" tag="$2" line content="" env_count=0
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  uninstall_path_guard "$file" "$file" current || return 1
  [ "$(stat -c %u "$file" 2>/dev/null)" = "$EUID" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    [[ "$line" == \#* ]] && continue
    case "$line" in
      Environment=LD_PRELOAD=/lib/libgcompat.so.0|Environment=LD_PRELOAD=/usr/lib/libgcompat.so.0|"Environment=LD_PRELOAD=$BASE_DIR/otter/compat/"*)
        env_count=$((env_count + 1))
        [ "$env_count" -le 1 ] && [[ "$line" != *../* && "$line" != *' '* && "$line" != *$'\t'* ]] || return 1
        continue ;;
    esac
    content+="$line"$'\n'
  done <"$file"
  [ "${content%$'\n'}" = "$(otter_legacy_unit_template "$tag")" ]
}

otter_systemd_unit_preflight() {
  local file="$1" name tag state frag drops
  name="${file##*/}"
  [[ "$name" =~ ^(singbox-manager-)?otter-([A-Za-z0-9][A-Za-z0-9._-]*)\.service$ ]] || return 1
  tag="${BASH_REMATCH[2]}"
  [ ! -e "$file.d" ] && [ ! -L "$file.d" ] || return 1
  otter_unit_template_matches "$file" "$tag" || return 1
  state="$(systemctl show -p LoadState --value "$name" 2>/dev/null)" || return 1
  [ "$state" = loaded ] || return 1
  frag="$(systemctl show -p FragmentPath --value "$name" 2>/dev/null)" || return 1
  [ "$frag" = "$file" ] || return 1
  drops="$(systemctl show -p DropInPaths --value "$name" 2>/dev/null)" || return 1
  [ -z "$drops" ]
}

otter_retire_systemd_units() {
  local archive="$1" dir="${OTTER_SYSTEMD_DIR:-/etc/systemd/system}" file name state
  local -a units=()
  local -A hashes=()
  for file in "$dir"/otter-*.service.d "$dir"/singbox-manager-otter-*.service.d; do
    if [ -e "$file" ] || [ -L "$file" ]; then print_err "Otter drop-in 来源不明，已保留服务和数据。"; return 1; fi
  done
  for file in "$dir"/otter-*.service "$dir"/singbox-manager-otter-*.service; do
    if [ -e "$file" ] || [ -L "$file" ]; then units+=("$file"); fi
  done
  if [ "${#units[@]}" -eq 0 ]; then
    if systemd_available && [ -f "$archive/systemd-units.tar" ]; then systemctl daemon-reload || return 1; fi
    return 0
  fi
  systemd_available || { print_err "旧 Otter systemd 单元仍在，但 systemd 不可用，已保留数据。"; return 1; }
  for file in "${units[@]}"; do
    otter_systemd_unit_preflight "$file" || { print_err "Otter 单元 $file 与旧模板不符或来源不明，已保留。"; return 1; }
    hashes["$file"]="$(sha256sum "$file")" || return 1
  done
  for file in "${units[@]}"; do
    name="${file##*/}"
    [ "$(sha256sum "$file" 2>/dev/null)" = "${hashes[$file]}" ] && otter_systemd_unit_preflight "$file" || return 1
    systemctl disable --now "$name" || return 1
    state="$(systemctl show -p ActiveState --value "$name" 2>/dev/null)" || return 1
    [ "$state" = inactive ] || { print_err "Otter 单元 $name 未确认停止，已保留数据。"; return 1; }
  done
  for file in "${units[@]}"; do
    [ "$(sha256sum "$file" 2>/dev/null)" = "${hashes[$file]}" ] && otter_systemd_unit_preflight "$file" || return 1
    rm -f -- "$file" || return 1
  done
  systemctl daemon-reload
}

otter_pid_is_running() {
  local pid="$1" state
  kill -0 "$pid" 2>/dev/null || return 1
  [ -r "/proc/$pid/stat" ] || return 0
  state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)" || return 0
  [ "$state" != Z ]
}

otter_pid_process_argv() {
  local pid="$1" argv
  argv="$(tr '\0' '\n' 2>/dev/null <"/proc/$pid/cmdline" && printf '.')" || return 1
  argv="${argv%.}"
  argv="${argv%$'\n'}"
  printf '%s.' "$argv"
}

otter_pid_process_start_time() {
  local pid="$1" stat_line stat_fields
  local -a stat_values=()
  stat_line="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 1
  stat_fields="${stat_line##*) }"
  [ "$stat_fields" != "$stat_line" ] || return 1
  read -r -a stat_values <<<"$stat_fields"
  [[ "${stat_values[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${stat_values[19]}"
}

otter_pid_process_matches() {
  local pid="$1" tag="$2" binary="$BASE_DIR/otter/bin/otter-server" root expected_bin proc_exe proc_args
  [ -x "$binary" ] && [ ! -L "$binary" ] && [ -f "$BASE_DIR/otter/$tag/server.toml" ] &&
    [ ! -L "$BASE_DIR/otter/$tag/server.toml" ] || return 1
  root="$(readlink -f "$BASE_DIR/otter" 2>/dev/null)" || return 1
  expected_bin="$root/bin/otter-server"
  proc_exe="$(readlink "/proc/$pid/exe" 2>/dev/null)" || return 1
  [ "$proc_exe" = "$expected_bin" ] || [ "$proc_exe" = "$expected_bin (deleted)" ] || return 1
  proc_args="$(otter_pid_process_argv "$pid")" || return 1
  proc_args="${proc_args%.}"
  [ "$proc_args" = "$expected_bin"$'\nrun\n--config\n'"$BASE_DIR/otter/$tag/server.toml" ]
}

otter_pid_identity_matches() {
  local pid="$1" tag="$2" expected_start="$3" before after
  before="$(otter_pid_process_start_time "$pid")" || return 1
  [ "$before" = "$expected_start" ] || return 1
  otter_pid_process_matches "$pid" "$tag" || return 1
  after="$(otter_pid_process_start_time "$pid")" || return 1
  [ "$after" = "$expected_start" ] || return 1
  otter_pid_process_matches "$pid" "$tag"
}

otter_retire_pid_files() {
  local root="$BASE_DIR/otter" file dir tag pid attempt proc proc_exe proc_args expected_bin expected_args matched start rc index other found
  local -a pid_files=() file_pids=() file_tags=() pids=() tags=() starts=()
  [ -e "$root" ] || [ -L "$root" ] || return 0
  [ -d "$root" ] && [ ! -L "$root" ] && [ -d /proc ] || return 1
  expected_bin="$(readlink -f "$root" 2>/dev/null)" || return 1
  expected_bin="$expected_bin/bin/otter-server"
  for file in "$root"/*/pid; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    dir="${file%/pid}"; tag="${dir##*/}"
    [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ ! -L "$dir" ] &&
      [ -f "$file" ] && [ ! -L "$file" ] || return 1
    pid="$(cat "$file" 2>/dev/null)" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    pid_files+=("$file"); file_pids+=("$pid"); file_tags+=("$tag")
  done
  for proc in /proc/[0-9]*; do
    [ -d "$proc" ] || continue
    pid="${proc##*/}"; matched=false
    if proc_exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null)"; then
      :
    else
      proc_exe=''
    fi
    if ! proc_args="$(otter_pid_process_argv "$pid")"; then
      if [ "$proc_exe" = "$expected_bin" ]; then
        kill -0 "$pid" 2>/dev/null && { print_err "Otter PID $pid 参数不可读，已保留数据。"; return 1; }
      elif [ -z "$proc_exe" ] && kill -0 "$pid" 2>/dev/null; then
        print_err "进程 $pid 的身份不可读，无法排除 Otter，已保留数据。"; return 1
      fi
      continue
    fi
    proc_args="${proc_args%.}"
    for dir in "$root"/*; do
      [ -d "$dir" ] && [ ! -L "$dir" ] || continue
      tag="${dir##*/}"
      [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
      [ -f "$dir/server.toml" ] && [ ! -L "$dir/server.toml" ] || continue
      expected_args="$expected_bin"$'\nrun\n--config\n'"$dir/server.toml"
      if [ "$proc_args" = "$expected_args" ]; then
        [ "$proc_exe" = "$expected_bin" ] || [ "$proc_exe" = "$expected_bin (deleted)" ] || {
          print_err "Otter PID $pid 的参数指向旧配置但可执行文件身份不符，已保留数据。"; return 1;
        }
        start="$(otter_pid_process_start_time "$pid")" || { print_err "Otter PID $pid 启动时间不可读，已保留数据。"; return 1; }
        otter_pid_identity_matches "$pid" "$tag" "$start" || { print_err "Otter PID $pid 身份或启动时间不稳定，已保留数据。"; return 1; }
        index=-1
        for ((other = 0; other < ${#pids[@]}; other++)); do
          if [ "${pids[$other]}" = "$pid" ]; then index="$other"; break; fi
        done
        if [ "$index" -ge 0 ]; then
          [ "${tags[$index]}" = "$tag" ] && [ "${starts[$index]}" = "$start" ] || return 1
        else
          pids+=("$pid"); tags+=("$tag"); starts+=("$start")
        fi
        matched=true
        break
      fi
    done
    if [ "$matched" != true ]; then
      case "$proc_args" in
      "$expected_bin"$'\nrun\n--config\n'"$root"/*)
        print_err "Otter PID $pid 参数包含旧数据路径但无法精确匹配，已保留数据。"; return 1 ;;
      esac
    fi
  done
  for ((index = 0; index < ${#file_pids[@]}; index++)); do
    pid="${file_pids[$index]}"
    if otter_pid_is_running "$pid"; then
      found=false
      for ((other = 0; other < ${#pids[@]}; other++)); do
        if [ "${pids[$other]}" = "$pid" ] && [ "${tags[$other]}" = "${file_tags[$index]}" ]; then found=true; break; fi
      done
      [ "$found" = true ] || { print_err "Otter PID $pid 身份不符，拒绝发送信号并保留数据。"; return 1; }
    fi
  done
  for ((index = 0; index < ${#pids[@]}; index++)); do
    pid="${pids[$index]}"; tag="${tags[$index]}"
    if ! otter_pid_is_running "$pid"; then continue; fi
    if ! otter_pid_identity_matches "$pid" "$tag" "${starts[$index]}"; then
      otter_pid_is_running "$pid" || continue
      print_err "Otter PID $pid 身份或启动时间已改变，拒绝发送信号并保留数据。"; return 1
    fi
    if ! kill -TERM "$pid" 2>/dev/null; then otter_pid_is_running "$pid" && return 1; fi
    for ((attempt = 0; attempt < 50; attempt++)); do otter_pid_is_running "$pid" || break; sleep 0.1; done
    if otter_pid_is_running "$pid"; then
      otter_pid_identity_matches "$pid" "$tag" "${starts[$index]}" || return 1
      if ! kill -KILL "$pid" 2>/dev/null; then otter_pid_is_running "$pid" && return 1; fi
      for ((attempt = 0; attempt < 20; attempt++)); do otter_pid_is_running "$pid" || break; sleep 0.1; done
      otter_pid_is_running "$pid" && return 1
    fi
  done
  for ((index = 0; index < ${#pid_files[@]}; index++)); do
    [ "$(cat "${pid_files[$index]}" 2>/dev/null)" = "${file_pids[$index]}" ] || return 1
    rm -f -- "${pid_files[$index]}" || return 1
  done
  return 0
}

otter_retire_records() {
  local archive="$1"
  json_update "$NODES_FILE" 'def is_otter: ((if type == "object" then (.protocol // "") else "" end) | tostring | ascii_downcase) == "otter"; with_entries(select(.value | is_otter | not))' || return 1
  # The jq filter is intentionally a single-quoted literal.
  # shellcheck disable=SC2016
  json_update "$SECRETS_FILE" --slurpfile retired "$archive/nodes.json" 'def is_otter: ((if type == "object" then (.protocol // "") else "" end) | tostring | ascii_downcase) == "otter"; reduce ($retired[0] | to_entries[] | select(.value | is_otter) | .key) as $tag (. ; del(.[$tag])) | with_entries(select(.value | is_otter | not))' || return 1
  if declare -F invalidate_port_caches_if_defined >/dev/null; then invalidate_port_caches_if_defined || return 1; fi
}

otter_retirement_apply() {
  local archive="$1" tmp
  otter_retirement_archive_create "$archive" || { print_err "Otter 退役归档失败或校验不通过，旧数据已保留。"; return 1; }
  if [ -f "$archive/complete" ]; then
    if otter_live_legacy_records_present; then print_err "Otter 退役完成后又出现旧记录或服务，已保留，归档未覆盖。"; return 1; fi
    return 0
  fi
  otter_retire_systemd_units "$archive" && otter_retire_pid_files && otter_retire_records "$archive" || return 1
  if [ -e "$BASE_DIR/otter" ] || [ -L "$BASE_DIR/otter" ]; then
    [ -d "$BASE_DIR/otter" ] && [ ! -L "$BASE_DIR/otter" ] && uninstall_no_mounts "$BASE_DIR/otter" || return 1
    rm -rf -- "$BASE_DIR/otter" || return 1
  fi
  tmp="$(mktemp "$archive/.complete.XXXXXX")" || return 1
  printf '%s\n' legacy-otter-v1 >"$tmp" && chmod 600 "$tmp" && mv -- "$tmp" "$archive/complete" || return 1
  print_info "旧 Otter 服务已退役；可恢复归档位于 $archive。"
}

retire_legacy_otter() {
  local archive took_lock=false rc=0
  archive="$(otter_retirement_archive_dir)"
  if [ ! -e "$archive" ] && [ ! -L "$archive" ] && ! otter_live_legacy_records_present; then return 0; fi
  if ! lock_owned_by_self; then acquire_lock || return 1; took_lock=true; fi
  otter_retirement_apply "$archive" || rc=1
  if [ "$took_lock" = true ]; then release_lock || rc=1; fi
  return "$rc"
}

uninstall_preflight() {
  local entry name expected owner
  [ "$(id -u 2>/dev/null)" = 0 ] || return 1
  for name in stat id grep rm; do command -v "$name" >/dev/null 2>&1 || return 1; done
  [ "$SERVICE_NAME" = 'singbox-manager' ] || return 1
  [ "$WATCHDOG_SERVICE_NAME" = 'singbox-manager-watchdog' ] || return 1
  [ "$WATCHDOG_TIMER_NAME" = 'singbox-manager-watchdog.timer' ] || return 1
  : "${MTP_BIN_PATH:=/usr/local/bin/mtp}"
  while IFS='|' read -r name expected owner; do
    [ -n "$name" ] || continue
    uninstall_path_guard "${!name}" "$expected" "${owner:-root}" || return 1
  done <<'SBM_UNINSTALL_TABLE'
BASE_DIR|/usr/local/etc/singbox-manager|root
LIB_DIR|/usr/local/lib/singbox-manager|root
INSTALL_BIN|/usr/local/bin/sbm|root
SINGBOX_BIN|/usr/local/bin/sing-box|root
MTP_BIN_PATH|/usr/local/bin/mtp|root
LOCK_FILE|/run/lock/singbox-manager.lock|root
WATCHDOG_TARGET|/usr/local/etc/singbox-manager/watchdog.sh|root
SYSTEMD_SERVICE_FILE|/etc/systemd/system/singbox-manager.service|root
SYSTEMD_WATCHDOG_SERVICE_FILE|/etc/systemd/system/singbox-manager-watchdog.service|root
SYSTEMD_WATCHDOG_TIMER_FILE|/etc/systemd/system/singbox-manager-watchdog.timer|root
OPENRC_SERVICE_FILE|/etc/init.d/singbox-manager|root
SBM_UNINSTALL_TABLE
  [ -d "$BASE_DIR" ] || return 1
  [ -d "$LIB_DIR" ] || return 1
  for entry in /usr/local/etc/singbox-manager /usr/local/lib/singbox-manager; do
    uninstall_no_mounts "$entry" || return 1
  done
  for name in SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE; do
    uninstall_unit_drift "${!name}" || return 1
  done
  return 0
}

uninstall_snapshot() {
  local txn="${SBM_UNINSTALL_BACKUP_ROOT:-/var/backups/singbox-manager}/uninstall-current" path
  local -a paths=()
  [ ! -e "$txn" ] || { print_err "已有卸载恢复包，请先检查 $txn 后重试。"; return 1; }
  install -d -m 0700 "$txn" || return 1
  for path in "$BASE_DIR" "$LIB_DIR" "$INSTALL_BIN" "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE"; do
    [ ! -e "$path" ] || paths+=("${path#/}")
  done
  [ ! -e "$SINGBOX_BIN" ] || paths+=("${SINGBOX_BIN#/}")
  if ! tar -cpf "$txn/files.tar" -C / -- "${paths[@]}" ||
     ! sha256_file "$txn/files.tar" >"$txn/files.sha256" ||
     ! capture_service_runtime_state "$txn"; then
    rm -rf -- "$txn"; return 1
  fi
  if command_exists crontab; then
    if crontab -l >"$txn/crontab.before" 2>"$txn/crontab.error"; then : >"$txn/crontab.present"
    elif grep -qi 'no crontab' "$txn/crontab.error"; then : >"$txn/crontab.absent"
    else rm -rf -- "$txn"; return 1; fi
  fi
  cat >"$txn/recover.sh" <<'RECOVER'
#!/usr/bin/env bash
set -eEuo pipefail
umask 077
[ "$(id -u)" = 0 ] || exit 1
BACKUP="$(cd "$(dirname "$0")" && pwd)"
[ ! -L "$BACKUP" ] && [ "$(stat -c %u "$BACKUP")" = 0 ] || exit 1
# Serialize extraction and runtime restore with installers and the normal CLI.
recovery_lock_timeout="${SBM_RECOVERY_LOCK_TIMEOUT:-30}"
[[ "$recovery_lock_timeout" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$recovery_lock_timeout" -le 120 ] || exit 1
command -v flock >/dev/null || { printf '恢复需要 flock；未写入安装文件。\n' >&2; exit 1; }
install -d -m 0755 /run/lock
[ ! -L /run/lock/singbox-manager.lock ] || exit 1
exec {LOCK_FD}>/run/lock/singbox-manager.lock
recovery_lock_deadline=$((SECONDS + recovery_lock_timeout))
until flock -n "$LOCK_FD"; do
  [ "$SECONDS" -lt "$recovery_lock_deadline" ] || { printf '恢复等待管理器锁超时；未写入安装文件。\n' >&2; exit 1; }
  sleep 1
done
LOCK_HELD=true
LOCK_OWNER_PID="$BASHPID"
cd "$BACKUP"
printf '%s  files.tar\n' "$(cat files.sha256)" | sha256sum -c -
# Restore only the exact manager-owned namespace recorded by this release.
tar -tf files.tar | awk '
  function allowed(path) {
    if (path == "usr/local/etc/singbox-manager" || index(path,"usr/local/etc/singbox-manager/") == 1) return 1
    if (path == "usr/local/lib/singbox-manager" || index(path,"usr/local/lib/singbox-manager/") == 1) return 1
    if (path == "usr/local/bin/sbm" || path == "usr/local/bin/sing-box") return 1
    if (path == "etc/init.d/singbox-manager") return 1
    if (index(path,"etc/systemd/system/") == 1) {
      unit = substr(path,length("etc/systemd/system/")+1)
      return unit ~ /^singbox-manager(-watchdog)?[.](service|timer)$/ ||
        unit ~ /^(singbox-manager-)?otter-[a-zA-Z0-9_-]+[.]service$/
    }
    return 0
  }
  {
    if (!allowed($0)) bad=1
    count=split($0,parts,"/")
    for (i=1;i<=count;i++) if (parts[i] == "..") bad=1
  }
  END {exit bad}'

tar -xpf files.tar -C /
if [ -f crontab.present ]; then
  current_cron="$(crontab -l 2>/dev/null || true)"
  { printf '%s\n' "$current_cron" | awk 'index($0,"/usr/local/etc/singbox-manager/watchdog.sh")==0';
    awk 'index($0,"/usr/local/etc/singbox-manager/watchdog.sh")>0' crontab.before; } | crontab -
fi
if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then systemctl daemon-reload; fi
export SBM_TEST_MODE=1
source /usr/local/bin/sbm
SBM_TEST_MODE=0
restore_service_runtime_state "$BACKUP"
printf 'restored\n' >"$BACKUP/stage"
printf '已恢复卸载前文件与原服务活动状态。\n'
RECOVER
  chmod 0700 "$txn/recover.sh" || return 1
  printf 'prepared\n' >"$txn/stage" || return 1
  UNINSTALL_TRANSACTION_DIR="$txn"
}

uninstall_project() {
  local tag tags txn stop_failed=0 path cron_before
  if ! confirm_yes "这将卸载 ${PROJECT_NAME}，是否继续？"; then
    print_info "已取消卸载。"
    return 1
  fi

  if ! uninstall_preflight; then
    print_err "卸载前置校验未通过：安装路径与预期不一致（被改写、被符号链接顶替、落在挂载点上，或服务单元被覆盖）。已拒绝删除，请人工核对后再操作。"
    return 1
  fi

  dependency_summary || true

  acquire_lock || return 1
  # Archive and retire legacy sidecars before the uninstall snapshot is created.
  retire_legacy_otter || { release_lock; return 1; }
  # Enumeration errors are not an empty installation. Capture before stopping anything.
  tags="$(iter_node_tags)" || { release_lock; return 1; }
  uninstall_snapshot || { release_lock; return 1; }
  txn="$UNINSTALL_TRANSACTION_DIR"
  while IFS= read -r tag; do
    [ -n "${tag}" ] || continue
    stop_argo_node "${tag}" || stop_failed=1
  done <<<"$tags"

  # BUG-06：卸载只能清理本实例资源。旧实现的 pkill -x darkhttpd 会顺带杀掉
  # 宿主机上其他项目（其他管理器/静态站点）的 darkhttpd，属跨实例破坏。
  # 停止失败时不得继续删除文件：状态未知时删除会留下无法解释的残留。
  sub_stop || stop_failed=1
  stop_service || stop_failed=1
  socks5_whitelist_cleanup || stop_failed=1
  if [ "$stop_failed" -ne 0 ]; then
    print_err "停止订阅/服务失败，已保留安装文件与配置，未执行删除。请先手工确认进程状态后重试。"
    release_lock
    return 1
  fi
  printf 'stopped\n' >"$txn/stage" || { release_lock; return 1; }

  if systemd_available; then
    if ! systemctl disable "${SERVICE_NAME}.service" >/dev/null 2>&1 ||
       ! systemctl disable --now "${WATCHDOG_TIMER_NAME}" >/dev/null 2>&1 ||
       ! rm -f "${SYSTEMD_SERVICE_FILE}" "${SYSTEMD_WATCHDOG_SERVICE_FILE}" "${SYSTEMD_WATCHDOG_TIMER_FILE}" ||
       ! systemctl daemon-reload; then
      print_err "卸载未完成，安装文件与恢复包已保留；服务可能已停止，请执行恢复命令：bash $txn/recover.sh"; release_lock; return 1
    fi
  elif openrc_available; then
    if ! rc-update del "${SERVICE_NAME}" default >/dev/null 2>&1 || ! rm -f "${OPENRC_SERVICE_FILE}"; then release_lock; return 1; fi
  fi

  if command_exists crontab; then
    cron_before="$(crontab -l 2>/dev/null)" || { [ -f "$txn/crontab.absent" ] || { release_lock; return 1; }; cron_before=''; }
    printf '%s\n' "$cron_before" | awk -v p="$WATCHDOG_TARGET" 'index($0,p)==0' | crontab - || { release_lock; return 1; }
  fi

  # Preserve dependency ownership evidence outside the directory being removed.
  # A failed copy must not silently degrade into legacy no-receipt deletion.
  local dep_receipt_tmp="" dep_baseline_tmp=""
  if [ -s "$(dependency_receipt_file)" ]; then
    dep_receipt_tmp="$txn/dependencies.tsv"
    if ! cp -f -- "$(dependency_receipt_file)" "$dep_receipt_tmp" || ! chmod 0600 "$dep_receipt_tmp"; then
      print_err "依赖回执保存失败；已保留安装与恢复包。"; release_lock; return 1
    fi
  fi
  if [ -s "$(dependency_baseline_file)" ]; then
    dep_baseline_tmp="$txn/dependencies.baseline"
    if ! cp -f -- "$(dependency_baseline_file)" "$dep_baseline_tmp" || ! chmod 0600 "$dep_baseline_tmp"; then
      print_err "依赖基线保存失败；已保留安装与恢复包。"; release_lock; return 1
    fi
  fi
  # The lock lives outside BASE_DIR and stays held through every removal.
  printf 'deleting\n' >"$txn/stage" || { release_lock; return 1; }
  if ! rm -rf "${BASE_DIR}" "${LIB_DIR}" "${INSTALL_BIN}"; then
    print_err "卸载删除阶段失败；恢复命令：bash $txn/recover.sh"; release_lock; return 1
  fi
  [ -z "$dep_receipt_tmp" ] || export SBM_DEPENDENCY_RECEIPT_FILE="$dep_receipt_tmp"
  [ -z "$dep_baseline_tmp" ] || export SBM_DEPENDENCY_BASELINE_FILE="$dep_baseline_tmp"
  if ! dependency_remove_binary core "${SINGBOX_BIN}"; then
    print_err "二进制清理未完成；恢复命令：bash $txn/recover.sh"; release_lock; return 1
  fi
  print_info "保留系统依赖包；卸载恢复包不包含发行版包管理器状态。"
  # Do not unlink the shared lock inode while another installer may be waiting.
  printf 'completed\n' >"$txn/stage" || { release_lock; return 1; }
  print_info "卸载恢复包已保留：$txn；恢复命令：bash $txn/recover.sh"
  print_info "保留 cloudflared（可能被其他项目共用）。"
  print_info "保留 mtp 共享入口（可能被其他管理器使用）。"
  release_lock
  print_ok "项目已卸载。"
  return 0
}
