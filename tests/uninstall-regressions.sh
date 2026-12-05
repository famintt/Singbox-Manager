#!/usr/bin/env bash
# Temporary paths, service/lock boundaries mocked, actual archive and deletion helpers.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
source "$ROOT/lib/io.sh"
source "$ROOT/lib/install.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
command_exists() { [ "$1" != crontab ] && command -v "$1" >/dev/null 2>&1; }
print_err() { printf '%s\n' "$*" >>"$TEMP/messages"; }
print_info() { :; }; print_warn() { :; }
print_ok() { printf 'success\n' >>"$TEMP/messages"; }
confirm_yes() { return 0; }; uninstall_preflight() { return 0; }
dependency_summary() { :; }; dependency_receipt_file() { printf '%s/receipt' "$BASE_DIR"; }
dependency_baseline_file() { printf '%s/baseline' "$BASE_DIR"; }
dependency_remove_binary() { rm -f -- "$2"; }
acquire_lock() { [ "$MODE" != lock ] || return 1; touch "$TEMP/locked"; }
release_lock() { rm -f "$TEMP/locked"; }
iter_node_tags() { [ "$MODE" != inventory ] || return 1; printf 'tunnel\n'; }
stop_argo_node() { [ "$MODE" != tunnel ]; }
sub_stop() { [ "$MODE" != sub ]; }
stop_service() { [ "$MODE" != service ]; }
socks5_whitelist_cleanup() { [ "$MODE" != firewall ]; }
systemd_available() { return 1; }; openrc_available() { return 1; }
capture_service_runtime_state() { printf '0\n' >"$1/service-active"; : >"$1/argo-active-tags"; }
rm() {
  case " $* " in *" $BASE_DIR "*) [ -f "$TEMP/locked" ] || fail 'deletion lost lock'; [ "$MODE" != delete ] || return 1 ;; esac
  command rm "$@"
}
cp() { [ "$MODE" != receipt ] || return 1; command cp "$@"; }
PROJECT_NAME=fixture
for MODE in lock inventory tunnel sub service firewall receipt delete success; do
  CASE="$TEMP/$MODE"; mkdir -p "$CASE/base" "$CASE/lib" "$CASE/bin" "$CASE/units"
  BASE_DIR="$CASE/base"; LIB_DIR="$CASE/lib"; INSTALL_BIN="$CASE/bin/sbm"
  SINGBOX_BIN="$CASE/bin/sing-box"; MTP_BIN_PATH="$CASE/bin/mtp"
  SYSTEMD_SERVICE_FILE="$CASE/units/main"; SYSTEMD_WATCHDOG_SERVICE_FILE="$CASE/units/watchdog"
  SYSTEMD_WATCHDOG_TIMER_FILE="$CASE/units/timer"; OPENRC_SERVICE_FILE="$CASE/units/openrc"
  WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"; LOCK_FILE="$TEMP/external.lock"
  SBM_UNINSTALL_BACKUP_ROOT="$CASE/backups"
  printf old >"$BASE_DIR/config"; printf old >"$LIB_DIR/module"
  printf receipt >"$BASE_DIR/receipt"; printf baseline >"$BASE_DIR/baseline"
  printf old >"$INSTALL_BIN"; printf old >"$SINGBOX_BIN"; printf old >"$MTP_BIN_PATH"
  : >"$TEMP/messages"
  if uninstall_project; then [ "$MODE" = success ] || fail "$MODE unexpectedly succeeded"
  else [ "$MODE" != success ] || fail 'successful uninstall failed'; fi
  [ ! -f "$TEMP/locked" ] || fail "$MODE leaked lock"
  if [ "$MODE" != success ]; then
    [ -f "$BASE_DIR/config" ] && [ -f "$LIB_DIR/module" ] || fail "$MODE removed installation"
    ! grep -q success "$TEMP/messages" || fail 'failure announced success'
  else
    [ ! -e "$BASE_DIR" ] && [ ! -e "$LIB_DIR" ] || fail 'uninstall retained project'
    [ "$(cat "$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current/stage")" = completed ] || fail receipt
  fi
  if [ "$MODE" != lock ] && [ "$MODE" != inventory ]; then
    txn="$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current"
    sha256_matches "$txn/files.tar" "$(cat "$txn/files.sha256")" || fail 'recovery archive invalid'
    bash -n "$txn/recover.sh" || fail 'recovery script invalid'
  fi
done
printf 'uninstall-regressions: 9 lock/inventory/stop/receipt-copy/cleanup/delete/success cases passed\n'
# Run the generated recovery entry against an actually held local flock.
# Only privileged identity/path boundaries are replaced; no archive operation may run.
mkdir -p "$TEMP/recovery-bin" "$TEMP/recovery-locks"
cat >"$TEMP/recovery-bin/id" <<'STUB'
#!/bin/sh
printf 0
STUB
cat >"$TEMP/recovery-bin/stat" <<'STUB'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then printf 0; else /usr/bin/stat "$@"; fi
STUB
cat >"$TEMP/recovery-bin/tar" <<'STUB'
#!/bin/sh
touch "$RECOVERY_ARCHIVE_CALLED"
exit 97
STUB
chmod 0755 "$TEMP/recovery-bin/"*
sed "s|/run/lock|$TEMP/recovery-locks|g" "$txn/recover.sh" >"$TEMP/recover-blocked.sh"
exec {held_recovery_fd}>"$TEMP/recovery-locks/singbox-manager.lock"
flock -n "$held_recovery_fd"
export RECOVERY_ARCHIVE_CALLED="$TEMP/archive-called"
if PATH="$TEMP/recovery-bin:$PATH" SBM_RECOVERY_LOCK_TIMEOUT=1 bash "$TEMP/recover-blocked.sh" >"$TEMP/blocked-recovery.log" 2>&1; then fail locked_recovery_passed; fi
[ ! -e "$RECOVERY_ARCHIVE_CALLED" ] || fail locked_recovery_touched_archive
grep -q '恢复等待管理器锁超时' "$TEMP/blocked-recovery.log" || fail recovery_failed_before_lock_boundary
flock -u "$held_recovery_fd"
exec {held_recovery_fd}>&-
printf 'uninstall-regressions: generated recovery blocks before archive inspection/extraction while lock held\n'
