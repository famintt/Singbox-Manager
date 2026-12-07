#!/bin/sh
# shellcheck shell=bash
# Alpine 等最小化系统自举：若当前 shell 不是 bash（例如纯净 Alpine 的 ash / sh install.sh），
# 先补齐 bash/curl 等常用依赖，再在 bash 下重新执行本脚本，确保其余部分（仅 bash 兼容）正常解析运行。
# 已是 bash 时（如 ubuntu bash -c 或 bash <(curl ...)）直接跳过，避免对进程替换 fd 二次读取。
if [ -z "${SBM_INSTALL_BOOTSTRAPPED:-}" ] && [ -z "${BASH_VERSION:-}" ]; then
  SBM_INSTALL_BOOTSTRAPPED=1
  export SBM_INSTALL_BOOTSTRAPPED

  has_cmd() { command -v "$1" >/dev/null 2>&1; }

  # 用不到的依赖也一并安装（sudo/unzip/vim 非本脚本必需，但便于用户在纯净系统上运维），
  # 包名全部硬编码为 alpine 官方命名，非 Alpine 发行版只提示不自动装。
  MIN_PACKAGES="bash curl wget util-linux coreutils"

  if has_cmd apk; then
    # 先更新索引再安装：纯净 Alpine 首次 apk add --no-cache 会因索引未初始化而失败，
    # 必须 apk update 先行（busybox 上实测缺 curl 即因此）。
    echo "[sbm] 检测到 Alpine，apk update 并安装缺失依赖（${MIN_PACKAGES}）..."
    apk update >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    apk add --no-cache ${MIN_PACKAGES} >/dev/null 2>&1 || true
    # 逐项兜底：apk 一次性批量装失败时逐个重试
    if ! has_cmd bash || ! has_cmd curl || ! has_cmd wget; then
      for pkg in ${MIN_PACKAGES}; do
        apk add --no-cache "${pkg}" >/dev/null 2>&1 || true
      done
    fi
  fi

  if ! has_cmd bash; then
    echo "缺少 bash，请先安装：apk add bash（或其它发行版对应方式）" >&2
    exit 1
  fi

  if ! has_cmd curl && ! has_cmd wget; then
    echo "缺少 curl/wget，请先安装。Alpine: apk update && apk add curl" >&2
    exit 1
  fi

  exec bash "$0" "$@"
fi

set -eEuo pipefail

umask 077

REPO_OWNER="famintt"
REPO_NAME="Singbox-Manager"
PROJECT_VERSION="v2.3.1"
PACKAGE_NAME="singbox-manager-${PROJECT_VERSION}.tar.gz"
# 发布流程：scripts/build-release-bundle.sh 构建可复现 bundle，其 SHA256 与此处一致
PACKAGE_SHA256="024fca591505560282a46c1b9f632ec6a904aec804581e18307b5e173ebd8837"
PACKAGE_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${PROJECT_VERSION}/${PACKAGE_NAME}"

# P3：失败路径（下载中断、校验不通过、解包失败）会留下 mktemp 目录/文件；
# 统一登记 + EXIT 清理，避免反复重试在 /tmp 堆积几十 MB 的残余包。
CLEANUP_PATHS=()
cleanup_paths() {
  local _p
  for _p in ${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}; do
    [ -n "${_p}" ] && rm -rf "${_p}" 2>/dev/null || true
  done
}
installer_exit() {
  local rc="$?"
  trap - EXIT INT TERM
  if [ -n "${_INSTALL_ROLLBACK_DIR:-}" ]; then
    rollback_script_update || { echo "恢复失败，保留事务目录。" >&2; rc=1; }
  fi
  cleanup_paths
  exit "$rc"
}
trap installer_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

INSTALL_BIN="${INSTALL_BIN:-/usr/local/bin/sbm}"
MTP_BIN="${MTP_BIN:-/usr/local/bin/mtp}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/singbox-manager}"
BASE_DIR="${BASE_DIR:-/usr/local/etc/singbox-manager}"
WATCHDOG_PATH="${BASE_DIR}/watchdog.sh"
UPSTREAM_ENV="${LIB_DIR}/upstream.env"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "请使用 root 用户运行。" >&2
  exit 1
fi

download() {
  local url="$1" out="$2" budget="${SBM_DOWNLOAD_TIMEOUT:-300}" started="$SECONDS" remaining
  [[ "$budget" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$budget" -le 86400 ] || return 1
  command -v timeout >/dev/null || { echo "需要 timeout（coreutils）保证下载预算。" >&2; return 1; }
  if command -v curl >/dev/null 2>&1; then
    if timeout -k 2 "$budget" curl -fsSL --retry 3 --retry-max-time "$budget" --connect-timeout 10 --max-time "$budget" --speed-time 30 --speed-limit 1024 "$url" -o "$out"; then return 0; fi
  fi
  remaining=$((budget - (SECONDS - started)))
  [ "$remaining" -gt 0 ] || return 1
  if command -v wget >/dev/null 2>&1; then
    timeout -k 2 "$remaining" wget -qO "$out" --tries=3 --timeout=30 "$url"
  else return 1; fi
}

run_bounded() {
  local seconds="${SBM_RUNTIME_TIMEOUT:-30}"
  [[ "$seconds" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$seconds" -le 120 ] || return 1
  command -v timeout >/dev/null 2>&1 || return 1
  timeout -k 2 "$seconds" "$@"
}

sha256_file() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" | awk '{print $1}'
  else
    openssl dgst -sha256 "$target" | awk '{print $2}'
  fi
}

verify_bundle() {
  local bundle="$1"
  local actual
  actual="$(sha256_file "$bundle")"
  if [ "$actual" != "$PACKAGE_SHA256" ]; then
    echo "安装包校验失败。" >&2
    echo "预期值: $PACKAGE_SHA256" >&2
    echo "实际值: $actual" >&2
    exit 1
  fi
}

print_err() { echo "$*" >&2; }
print_warn() { echo "$*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
sha256_matches() { [ "$(sha256_file "$1")" = "$2" ]; }
install_atomic() {
  local src="$1" dst="$2" mode="$3" tmp
  tmp="${dst}.tmp.${BASHPID}"
  if ! install -m "$mode" "$src" "$tmp" || ! mv -f -- "$tmp" "$dst"; then
    rm -f -- "$tmp"
    return 1
  fi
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
      tar -cf "$txn/snapshot.tar" -C "$txn" backup paths.tsv runtime-managed service-active argo-active-tags otter-active-tags || failed=1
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

restore_script_update_runtime_context() {
  local txn="$1" module
  sha256_matches "$txn/snapshot.tar" "$(cat "$txn/snapshot.sha256" 2>/dev/null)" || return 1
  [ -s "$txn/boot.sha256" ] && [ -r "$txn/recovery-context.sh" ] || return 1
  (cd "$txn" && sha256sum -c boot.sha256 >/dev/null 2>&1) || return 1
  # 此函数仅在隔离子 shell 执行；绝不 source 会重置 trap 的旧 env。
  # shellcheck source=/dev/null
  . "$txn/recovery-context.sh" || return 1
  for module in io fmt storage dependency settings network cert render links node-add node-spec node-auto node-cmd argo otter resources tune service sub sub-report install menu cli-add cli; do
    if [ ! -r "$txn/backup/lib/$module.sh" ]; then
      case "$module" in dependency|otter|resources) continue ;; *) return 1 ;; esac
    fi
    # shellcheck source=/dev/null
    . "$txn/backup/lib/$module.sh" || return 1
  done
  # shellcheck source=/dev/null
  . "$txn/recovery-functions.sh" || return 1
  rollback_script_update "$txn"
}

rollback_script_update() {
  local txn="${1:-${_INSTALL_ROLLBACK_DIR:-${BASE_DIR}/.script-update}}" key path restore tag failed=0
  [ -f "$txn/ready" ] || return 0
  if [ -f "$txn/runtime-managed" ] && ! declare -F restore_service_runtime_state >/dev/null 2>&1; then
    # 恢复函数与旧模块只存在于子进程，安装器自身的 EXIT/信号 trap 保持原样。
    (trap - EXIT ERR INT TERM; restore_script_update_runtime_context "$txn") || return 1
    _INSTALL_ROLLBACK_DIR=""
    _INSTALL_TRANSACTION_OWNER=""
    return 0
  fi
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
  for module in env io fmt storage dependency settings network cert render links node-add node-spec node-auto node-cmd argo otter resources tune service sub sub-report install menu cli-add cli; do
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
  # 删除候选版本不再提供的旧模块，失败同样回滚。
  for file in "$LIB_DIR"/*.sh; do
    [ -e "$file" ] || continue
    [ -f "$root/lib/${file##*/}" ] || rm -f -- "$file" || return 1
  done
}

install_bundle() {
  local bundle="$1" tmpdir root_dir
  tmpdir="$(mktemp -d)" || return 1
  CLEANUP_PATHS+=("$tmpdir")
  validate_project_archive "$bundle" && tar -xzf "$bundle" -C "$tmpdir" || return 1
  root_dir="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [ -n "$root_dir" ] && validate_project_generation "$root_dir" "$PROJECT_VERSION" || { print_err "发布包结构、版本或语法校验失败。"; return 1; }
  recover_script_update_transaction || return 1
  begin_script_update_transaction || return 1
  if ! install_project_generation "$root_dir"; then
    rollback_script_update || print_err "自动恢复失败，请重新运行安装器。"
    return 1
  fi
  commit_script_update_transaction || return 1
  rm -rf "$tmpdir"
}

resolve_action() {
  # 显式传入动作（rep / ins）优先生效；未传参但检测到节点环境变量时，
  # 默认走非破坏性的 ins（追加），避免残留变量静默触发覆盖式重装
  local action="${1:-}"
  local var
  if [ -n "${action}" ]; then
    printf '%s' "${action}"
    return 0
  fi
  for var in vlrt snpt wspt tupt anypt hypt socks5pt argo; do
    if [ -n "${!var:-}" ]; then
      printf 'ins'
      return 0
    fi
  done
  printf ''
}

main() {
  local bundle action mtp_install_done lock_wait
  command_exists flock || { print_err "安装事务需要 flock，请先安装 util-linux。"; return 1; }
  install -d -m 700 "$BASE_DIR" || return 1
  install -d -m 0755 /run/lock || return 1
  exec {INSTALL_LOCK_FD}>/run/lock/singbox-manager.lock
  # BusyBox 的 flock 不支持 -w（Alpine 等精简系统默认就是它），退回非阻塞重试。
  if ! flock -w 30 "$INSTALL_LOCK_FD" 2>/dev/null; then
    lock_wait=0
    while ! flock -n "$INSTALL_LOCK_FD" 2>/dev/null; do
      lock_wait=$((lock_wait + 1))
      if [ "$lock_wait" -ge 30 ]; then
        flock -u "$INSTALL_LOCK_FD" 2>/dev/null || true
        print_err "无法获取安装事务锁（锁被占用或 flock 不支持等待）。"
        return 1
      fi
      sleep 1
    done
  fi
  recover_script_update_transaction || return 1
  bundle="$(mktemp)"
  CLEANUP_PATHS+=("$bundle")
  if [ -n "${SBM_LOCAL_BUNDLE:-}" ]; then
    [ -f "$SBM_LOCAL_BUNDLE" ] && [ ! -L "$SBM_LOCAL_BUNDLE" ] && cp -- "$SBM_LOCAL_BUNDLE" "$bundle" || return 1
  elif ! download "${PACKAGE_URL}" "${bundle}"; then
    rm -f "${bundle}"
    echo "下载发布包失败：${PACKAGE_URL}" >&2
    exit 1
  fi
  verify_bundle "${bundle}"
  install_bundle "${bundle}"
  rm -f "${bundle}"
  flock -u "$INSTALL_LOCK_FD"
  exec {INSTALL_LOCK_FD}>&-
  echo "Singbox Manager ${PROJECT_VERSION} 项目文件安装完成：${INSTALL_BIN} / ${MTP_BIN}"

  # MTProxy 独立脚本：设了 mtpt 即调用 mtp 完成安装（与 sbm 动作完全独立）
  mtp_install_done=0
  if [ -n "${mtpt:-}" ]; then
    bash "${MTP_BIN}" || {
      echo "MTProxy 安装失败。" >&2
      exit 1
    }
    mtp_install_done=1
  fi

  action="$(resolve_action "$@")"
  if [ -n "${action}" ]; then
    exec "${INSTALL_BIN}" "${action}"
  fi
  # 既无可解析的 sbm 动作又已单独安装 mtp：直接进入 mtp 的命令入口返回（匹配页面只填 mtpt 的场景）
  if [ "${mtp_install_done}" = "1" ]; then
    exit 0
  fi
  exec "${INSTALL_BIN}"
}

main "$@"
