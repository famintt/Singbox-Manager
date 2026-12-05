#!/usr/bin/env bash
# Account/ownership operations are mocked; actual filesystem modes and lifecycle are exercised.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
BASE_DIR="$TEMP/base"; LIB_DIR="$TEMP/lib"; SBM_TEST_MODE=0
source "$ROOT/lib/env.sh"
source "$ROOT/lib/storage.sh"
source "$ROOT/lib/service.sh"
ensure_service_identity() { :; }
id() { [ "${1:-}" != singbox-manager ] || return 0; command id "$@"; }
chown() { :; }
install() {
  local -a argv=()
  while [ "$#" -gt 0 ]; do
    case "$1" in -o|-g) shift 2 ;; *) argv+=("$1"); shift ;; esac
  done
  command install "${argv[@]}"
}
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
assert_modes() {
  [ "$(stat -c %a "$BASE_DIR")" = 710 ] || fail BASE_traversal
  [ "$(stat -c %a "$CONFIG_FILE")" = 640 ] || fail config_read
  [ "$(stat -c %a "$NODES_FILE")" = 600 ] || fail admin_secret
  [ "$(stat -c %a "$RUNTIME_DIR/core")" = 700 ] || fail writable_cache
}
init_storage; assert_modes
printf key >"$CERT_DIR/test.key"; chmod 0600 "$CERT_DIR/test.key"
sanitize_permissions; assert_modes
[ "$(stat -c %a "$CERT_DIR/test.key")" = 640 ] || fail cert_read
init_storage; assert_modes
source "$ROOT/lib/sub.sh"
sub_dir() { printf '%s/sub' "$BASE_DIR"; }
sub_public_dir() { printf '%s/sub/public' "$BASE_DIR"; }
sub_local_port() { printf 18081; }
sub_http_log() { printf '%s/sub.log' "$LOG_DIR"; }
sub_http_pid_file() { printf '%s/sub.pid' "$RUNTIME_DIR"; }
read_pid_file() { printf 42; }
sub_http_process_ok() { return 0; }
sub_http_start; assert_modes
ln -s "$TEMP/outside" "$LOG_DIR/sing-box.log.link"
rm "$LOG_DIR/sing-box.log"
mv "$LOG_DIR/sing-box.log.link" "$LOG_DIR/sing-box.log"
if prepare_service_permissions; then fail symlink; fi
printf 'permissions-regressions: init/sanitize/reinit maintain traversal and protected secrets; symlink refused\n'
