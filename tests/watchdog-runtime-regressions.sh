#!/usr/bin/env bash
# Standalone watchdog startup must bound checks and release inherited manager locks.
# shellcheck disable=SC1091,SC2034,SC2317
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
CHILD_PID=""
cleanup() {
  if [ -n "$CHILD_PID" ]; then kill "$CHILD_PID" 2>/dev/null || true; wait "$CHILD_PID" 2>/dev/null || true; fi
  rm -rf -- "$TEMP"
}
trap cleanup EXIT
BASE_DIR="$TEMP/base"
source "$ROOT/lib/env.sh"
source "$ROOT/lib/io.sh"
source "$ROOT/lib/service.sh"
PID_FILE="$RUNTIME_DIR/sing-box.pid"
# Load the actual helper without invoking the host-facing watchdog main.
# shellcheck source=/dev/null
source <(sed -n '/^start_non_systemd_singbox() {$/,/^}$/p' "$ROOT/scripts/watchdog.sh")
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_warn() { :; }
rotate_log_file() { :; }
go_mem_limit_value() { printf 96MiB; }
resource_go_gc_value() { printf off; }
mkdir -p "$RUNTIME_DIR" "$LOG_DIR"
CONFIG_FILE="$TEMP/config.json"; printf '{}\n' >"$CONFIG_FILE"
SINGBOX_BIN="$TEMP/fake-singbox"
export WATCHDOG_TEST_DIR="$TEMP"
cat >"$SINGBOX_BIN" <<'BIN'
#!/usr/bin/env bash
case "$1" in
  check)
    case "$(cat "$WATCHDOG_TEST_DIR/mode")" in
      fail) exit 42 ;;
      hang) sleep 30 ;;
      pass) exit 0 ;;
    esac
    ;;
  run)
    printf '%s:%s\n' "${GOMEMLIMIT:-}" "${GOGC:-}" >"$WATCHDOG_TEST_DIR/child-env"
    exec sleep 30
    ;;
  *) exit 99 ;;
esac
BIN
chmod 0755 "$SINGBOX_BIN"
SBM_RUNTIME_TIMEOUT=1
for mode in fail hang; do
  printf '%s\n' "$mode" >"$TEMP/mode"
  SECONDS=0
  start_non_systemd_singbox
  [ "$SECONDS" -le 4 ] || fail unbounded_config_check
  [ ! -e "$PID_FILE" ] || fail wrote_pid_after_failed_check
  [ ! -e "$TEMP/child-env" ] || fail launched_after_failed_check
done
printf 'pass\n' >"$TEMP/mode"
exec {LOCK_FD}>"$TEMP/manager.lock"
flock -n "$LOCK_FD" || fail initial_lock
start_non_systemd_singbox
CHILD_PID="$(read_pid_file "$PID_FILE")"
for _ in {1..100}; do [ -s "$TEMP/child-env" ] && break; sleep 0.01; done
[ "$(cat "$TEMP/child-env")" = 96MiB:off ] || fail lost_runtime_environment
kill -0 "$CHILD_PID" || fail child_exited
exec {LOCK_FD}>&-
LOCK_FD=""
flock -n "$TEMP/manager.lock" true || fail child_retained_manager_lock
# Match the renderer's core cache path and preserve open caches.
source <(sed -n '/^ensure_log_rotation() {$/,/^}$/p' "$ROOT/scripts/watchdog.sh")
LOG_ROTATE_SIZE_MB=1
mkdir -p "$RUNTIME_DIR/core"
truncate -s 2097152 "$RUNTIME_DIR/core/cache.db"
truncate -s 2097152 "$RUNTIME_DIR/cache.db"
singbox_process_running() { return 0; }
ensure_log_rotation
[ -f "$RUNTIME_DIR/core/cache.db" ] && [ -f "$RUNTIME_DIR/cache.db" ] || fail removed_open_cache
singbox_process_running() { return 1; }
ensure_log_rotation
[ ! -e "$RUNTIME_DIR/core/cache.db" ] && [ ! -e "$RUNTIME_DIR/cache.db" ] || fail stale_cache_path
printf 'watchdog-runtime-regressions: bounded checks, rejected bad checks, runtime environment and inherited lock passed\n'
