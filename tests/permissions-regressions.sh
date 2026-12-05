#!/usr/bin/env bash
# Exercise modes, lifecycle and lock ordering; root runs also use a real dropped UID reader.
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
  command install "${argv[@]}" || return 1
  if [ "${CHECK_EVERY_STEP:-0}" = 1 ]; then assert_service_access; fi
}
chmod() {
  command chmod "$@" || return 1
  if [ "${CHECK_EVERY_STEP:-0}" = 1 ]; then assert_service_access; fi
}
fail() { printf 'FAIL %s\n' "$*"; exit 1; }
assert_modes() {
  [ "$(stat -c %a "$BASE_DIR")" = 710 ] || fail BASE_traversal
  [ "$(stat -c %a "$CONFIG_FILE")" = 640 ] || fail config_read
  [ "$(stat -c %a "$NODES_FILE")" = 600 ] || fail admin_secret
  [ "$(stat -c %a "$RUNTIME_DIR/core")" = 700 ] || fail writable_cache
}
assert_service_access() {
  local path
  for path in "$BASE_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR"; do
    [ "$(stat -c %a "$path")" = 710 ] || fail "transient traversal revoked: $path"
  done
  for path in "$CONFIG_FILE" "$CERT_DIR/test.key"; do
    [ "$(stat -c %a "$path")" = 640 ] || fail "transient service read revoked: $path"
  done
}
init_storage; assert_modes
printf key >"$CERT_DIR/test.key"; chmod 0600 "$CERT_DIR/test.key"
sanitize_permissions; assert_modes
[ "$(stat -c %a "$CERT_DIR/test.key")" = 640 ] || fail cert_read
init_storage; assert_modes
# Check each intermediate chmod/install boundary, not only the eventual repaired modes.
CHECK_EVERY_STEP=1
init_storage; sanitize_permissions
CHECK_EVERY_STEP=0
# A failed lock contender must perform no storage initialization or permission repair.
LOCK_FILE="$TEMP/external.lock"; LOCK_DIR_FALLBACK="$LOCK_FILE.d"
try_acquire_lock || fail owner_lock
(
  LOCK_HELD=false; LOCK_OWNER_PID=""; LOCK_FD=""
  init_storage() { fail contender_initialized_storage; }
  if try_acquire_lock; then fail contender_acquired_held_lock; fi
)
release_lock
# Exercise real kernel access checks with a dropped UID/GID while maintenance runs.
# No user accounts or host paths are modified. Non-root runs keep the boundary checks above.
if [ "$(command id -u)" = 0 ] && command -v setpriv >/dev/null && command -v python3 >/dev/null; then
  command chmod 0711 "$TEMP"
  chown() { command chown "${1//singbox-manager/65534}" "${@:2}"; }
  prepare_service_permissions
  cat >"$TEMP/read-service.py" <<'PY'
import pathlib, sys, time
base, marker, finish = map(pathlib.Path, sys.argv[1:])
reads = 0
while not finish.exists():
    for name in ('config.json', 'certs/test.key'):
        (base / name).read_bytes()
    reads += 1
    if reads == 1:
        marker.touch()
    time.sleep(0.001)
print('dropped-identity reads:', reads)
PY
  command chmod 0644 "$TEMP/read-service.py"
  # The reader writes readiness outside the private state, using synthetic data only.
  command chmod 0777 "$TEMP"
  setpriv --reuid=65534 --regid=65534 --clear-groups python3 "$TEMP/read-service.py" "$BASE_DIR" "$TEMP/reader-ready" "$TEMP/reader-done" >"$TEMP/reader.log" 2>&1 &
  reader=$!
  for _ in {1..50}; do [ ! -f "$TEMP/reader-ready" ] || break; sleep .02; done
  [ -f "$TEMP/reader-ready" ] || { cat "$TEMP/reader.log"; fail reader_start; }
  for _ in {1..8}; do init_storage; sanitize_permissions; done
  : >"$TEMP/reader-done"
  wait "$reader" || { cat "$TEMP/reader.log"; fail service_access_race; }
  cat "$TEMP/reader.log"
  if setpriv --reuid=65534 --regid=65534 --clear-groups cat "$NODES_FILE" >/dev/null 2>&1; then fail admin_became_readable; fi
  if setpriv --reuid=65534 --regid=65534 --clear-groups cat "$SECRETS_FILE" >/dev/null 2>&1; then fail secret_became_readable; fi
fi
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
printf 'permissions-regressions: preserved service-read boundaries and admin secrecy; lock contender read-only; symlink refused\n'
