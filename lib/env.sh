#!/usr/bin/env bash
# 运行期共享全局（LOCK_*/PUBLIC_IP_CACHE/HAS_PUBLIC_IPV4/CLOUDFLARED_LATEST_CACHE/NODE_META 等）
# 由 lib/*.sh 各模块消费，跨文件引用 shellcheck 不可见，文件级豁免 SC2034。
# shellcheck disable=SC2034
set -eEuo pipefail

umask 077

PROJECT_NAME="${PROJECT_NAME:-Singbox Manager}"
BASE_DIR="${BASE_DIR:-/usr/local/etc/singbox-manager}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/singbox-manager}"
CONFIG_FILE="${CONFIG_FILE:-${BASE_DIR}/config.json}"
NODES_FILE="${NODES_FILE:-${BASE_DIR}/nodes.json}"
SECRETS_FILE="${SECRETS_FILE:-${BASE_DIR}/secrets.json}"
SETTING_FILE="${SETTING_FILE:-${BASE_DIR}/settings.json}"
CERT_DIR="${CERT_DIR:-${BASE_DIR}/certs}"
LOG_DIR="${LOG_DIR:-${BASE_DIR}/logs}"
RUNTIME_DIR="${RUNTIME_DIR:-${BASE_DIR}/runtime}"
if [ "$BASE_DIR" = /usr/local/etc/singbox-manager ]; then
  LOCK_FILE="${LOCK_FILE:-/run/lock/singbox-manager.lock}"
else
  LOCK_FILE="${LOCK_FILE:-${BASE_DIR}/.lock}"
fi
LOCK_TIMEOUT="${LOCK_TIMEOUT:-30}"
LOG_ROTATE_SIZE_MB="${LOG_ROTATE_SIZE_MB:-50}"
LOG_ROTATE_BACKUPS="${LOG_ROTATE_BACKUPS:-3}"

SINGBOX_BIN="${SINGBOX_BIN:-/usr/local/bin/sing-box}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
SERVICE_NAME="${SERVICE_NAME:-singbox-manager}"
DEFAULT_CDN_DOMAIN="${DEFAULT_CDN_DOMAIN:-saas.sin.fan}"

COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"
COLOR_BLUE="\033[1;34m"
COLOR_RESET="\033[0m"
COLOR_NUM_HL="\033[1;92m"
if [ -n "${NO_COLOR+x}" ] || [ ! -t 1 ] || [ "${TERM:-dumb}" = dumb ]; then
  COLOR_GREEN=""; COLOR_YELLOW=""; COLOR_RED=""; COLOR_BLUE=""; COLOR_RESET=""; COLOR_NUM_HL=""
fi
SERVICE_USER="singbox-manager"
SERVICE_GROUP="singbox-manager"

LOCK_HELD="${LOCK_HELD:-false}"
LOCK_FD="${LOCK_FD:-}"
LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
PUBLIC_IP_CACHE="${PUBLIC_IP_CACHE:-}"
HAS_PUBLIC_IPV4=""
CLOUDFLARED_LATEST_CACHE=""
CLOUDFLARED_VERSION_CACHE=""
NODE_META=()
# 9.2：证书指纹进程级缓存（key 为"证书路径|mtime"），须在 env.sh（源文件最外层）声明，
# 否则会被 sbm_load_all 的函数作用域吞掉变为局部变量。
declare -A CERT_FP_CACHE=()
_METADATA_PORTS=""
_SYSTEM_PORTS=""
_NET_TUNE_APPLIED=""

# 模块统一加载：source 顺序即依赖顺序，sb.sh / watchdog.sh / 安装校验共用。
# 开发态优先读 SOURCE_ROOT（源码目录），否则读安装态 LIB_DIR。
SBM_MODULES=(env io fmt storage dependency settings network cert render links node-add node-spec node-auto node-cmd argo resources tune service sub sub-report install menu cli-add cli)

# Child services must not retain the manager's advisory lock after the command exits.
exec_without_manager_lock() {
  local child_lock_fd="${LOCK_FD:-}"
  if [[ "$child_lock_fd" =~ ^[0-9]+$ ]]; then exec {child_lock_fd}>&-; fi
  trap '' HUP
  exec "$@"
}

sbm_module_path() {
  local m="$1"
  if [ -n "${SOURCE_ROOT:-}" ] && [ -f "${SOURCE_ROOT}/lib/${m}.sh" ]; then
    printf '%s' "${SOURCE_ROOT}/lib/${m}.sh"
  elif [ -f "${LIB_DIR}/${m}.sh" ]; then
    printf '%s' "${LIB_DIR}/${m}.sh"
  fi
}

sbm_load_all() {
  local m f recovery_lib=""
  if [ -f "${BASE_DIR}/.script-update/ready" ]; then
    recovery_lib="${BASE_DIR}/.script-update/backup/lib"
    if [ ! -s "${BASE_DIR}/.script-update/boot.sha256" ] || ! (cd "${BASE_DIR}/.script-update" && sha256sum -c boot.sha256 >/dev/null 2>&1); then
      print_err "升级恢复引导文件校验失败，未加载旧库；事务目录已保留。"
      return 1
    fi
    [ -d "$recovery_lib" ] && [ -r "${BASE_DIR}/.script-update/recovery-functions.sh" ] || {
      print_err "升级恢复库或恢复函数缺失，已拒绝加载可能不完整的新库。"
      return 1
    }
  fi
  for m in "${SBM_MODULES[@]}"; do
    if [ -n "$recovery_lib" ]; then
      # Preserve the current safe trap/loader implementation while loading a consistent old module set.
      [ "$m" != env ] || continue
      f="$recovery_lib/$m.sh"
    else
      f="$(sbm_module_path "$m")"
    fi
    if [ -z "$f" ] || [ ! -r "$f" ]; then
      echo "未找到 lib/$m.sh。" >&2
      return 1
    fi
    # shellcheck source=/dev/null
    . "$f"
  done
  if [ -n "$recovery_lib" ]; then
    # shellcheck source=/dev/null
    . "${BASE_DIR}/.script-update/recovery-functions.sh" || return 1
    setup_common_traps
    # The previous entry has no startup recovery hook: complete recovery inside this loader.
    recover_pending_transactions || return 1
  fi
  return 0
}

require_bash4() {
  if [ -z "${BASH_VERSION:-}" ] || [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    echo "需要 bash 4.0 及以上版本（当前：${BASH_VERSION:-未知}）。" >&2
    exit 1
  fi
}

hl_num() {
  local v="${1:-}"
  case "${v}" in
  '' | *[!0-9.]*) printf '%s' "${v}" ;;
  *) printf '%b%s%b' "${COLOR_NUM_HL}" "${v}" "${COLOR_RESET}" ;;
  esac
}

print_ok() {
  echo -e "${COLOR_GREEN}[成功]${COLOR_RESET} $*"
}

print_warn() {
  echo -e "${COLOR_YELLOW}[警告]${COLOR_RESET} $*" >&2
}

print_err() {
  echo -e "${COLOR_RED}[错误]${COLOR_RESET} $*" >&2
}

print_info() {
  echo -e "${COLOR_BLUE}[信息]${COLOR_RESET} $*"
}

fatal() {
  print_err "$*"
  exit 1
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    fatal "请使用 root 用户运行。"
  fi
}

setup_common_traps() {
  _COMMON_TRAP_OWNER="${BASHPID}"
  _COMMON_FINISHING=false
  trap 'finish_common_exit "$?"' EXIT
  trap 'finish_common_exit 130' INT
  trap 'finish_common_exit 143' TERM
  trap 'handle_common_error "${BASH_SOURCE[1]:-${BASH_SOURCE[0]:-<shell>}}" "${BASH_LINENO[0]:-0}" "$?"' ERR
}

abort_transaction() {
  [ "${_COMMON_TRAP_OWNER:-}" = "${BASHPID}" ] || return 0
  declare -F lock_owned_by_self >/dev/null && lock_owned_by_self || return 0
  local rc=0
  if [ -f "${BASE_DIR}/.script-update/ready" ] || [ -n "${_INSTALL_ROLLBACK_DIR:-}" ]; then
    if declare -F rollback_script_update >/dev/null; then rollback_script_update || rc=1; else rc=1; fi
  fi
  if [ -f "${BASE_DIR}/.auto-transaction/ready" ] || [ -n "${_AUTO_ROLLBACK_DIR:-}" ]; then
    if declare -F rollback_auto_install >/dev/null; then rollback_auto_install || rc=1; else rc=1; fi
  fi
  return "$rc"
}

finish_common_exit() {
  local rc="${1:-1}"
  # Subshells inherit EXIT/ERR traps but never own the parent transaction or lock.
  if [ "${_COMMON_TRAP_OWNER:-}" != "${BASHPID}" ]; then exit "$rc"; fi
  [ "${_COMMON_FINISHING:-false}" != true ] || exit "$rc"
  _COMMON_FINISHING=true
  trap - EXIT ERR
  trap '' INT TERM
  if ! abort_transaction; then
    print_err "自动恢复失败，事务标记已保留；下次启动将重试。"
    [ "$rc" -ne 0 ] || rc=1
  fi
  if declare -F release_lock >/dev/null; then release_lock || { [ "$rc" -ne 0 ] || rc=1; }; fi
  exit "$rc"
}

handle_common_error() {
  local source_file="$1" line_no="$2" exit_code="$3"
  print_err "命令执行失败：${source_file}:${line_no}"
  finish_common_exit "$exit_code"
}

recover_pending_transactions() {
  local took_lock=false rc=0 has_pending=false
  if [ -f "${BASE_DIR}/.script-update/ready" ] || [ -f "${BASE_DIR}/.auto-transaction/ready" ]; then has_pending=true; fi
  if [ "$has_pending" = true ]; then
    if ! lock_owned_by_self; then acquire_lock || return 1; took_lock=true; fi
    if [ -f "${BASE_DIR}/.script-update/ready" ]; then
      if declare -F recover_script_update_transaction >/dev/null; then recover_script_update_transaction || rc=1; else rc=1; fi
    fi
    if [ "$rc" -eq 0 ] && [ -f "${BASE_DIR}/.auto-transaction/ready" ]; then
      recover_auto_install_transaction || rc=1
    fi
  fi
  if [ "$rc" -eq 0 ] && declare -F retire_legacy_otter >/dev/null; then
    retire_legacy_otter || rc=1
  fi
  if [ "$took_lock" = true ]; then release_lock || rc=1; fi
  return "$rc"
}
