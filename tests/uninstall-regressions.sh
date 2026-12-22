#!/usr/bin/env bash
# Temporary paths, service/lock boundaries mocked, actual archive and deletion helpers.
# Globals are consumed by sourced lifecycle functions.
# shellcheck disable=SC2034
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
retire_legacy_otter() {
  [ -f "$TEMP/locked" ] || fail retirement_without_lock
  [ "$MODE" = reuse ] || [ ! -e "$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current" ] || fail retirement_after_snapshot
  [ "$MODE" != retirement ]
}
iter_node_tags() { [ "$MODE" != inventory ] || return 1; printf 'tunnel\n'; }
stop_argo_node() { [ "$MODE" != tunnel ]; }
sub_stop() { [ "$MODE" != sub ]; }
stop_service() { [ "$MODE" != service ]; }
socks5_whitelist_cleanup() { [ "$MODE" != firewall ]; }
systemd_available() { case "$MODE" in disable-main|disable-timer|daemon-reload) return 0 ;; *) return 1 ;; esac; }
openrc_available() { return 1; }
systemctl() {
  printf '%s\n' "$*" >>"$TEMP/systemctl-events"
  case "$MODE:$*" in
    'disable-main:disable singbox-manager.service'|'disable-timer:disable --now singbox-manager-watchdog.timer'|'daemon-reload:daemon-reload') return 73 ;;
  esac
  return 0
}
capture_service_runtime_state() { printf '0\n' >"$1/service-active"; : >"$1/argo-active-tags"; }
rm() {
  case " $* " in *" $BASE_DIR "*) [ -f "$TEMP/locked" ] || fail 'deletion lost lock'; [ "$MODE" != delete ] || return 1 ;; esac
  command rm "$@"
}
cp() { [ "$MODE" != receipt ] || return 1; command cp "$@"; }
PROJECT_NAME=fixture
SERVICE_NAME=singbox-manager
WATCHDOG_TIMER_NAME=singbox-manager-watchdog.timer
for MODE in lock retirement inventory tunnel sub service firewall disable-main disable-timer daemon-reload receipt delete success; do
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
  if [ "$MODE" != lock ] && [ "$MODE" != retirement ] && [ "$MODE" != inventory ]; then
    txn="$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current"
    sha256_matches "$txn/files.tar" "$(cat "$txn/files.sha256")" || fail 'recovery archive invalid'
    bash -n "$txn/recover.sh" || fail 'recovery script invalid'
  fi
done
printf 'uninstall-regressions: 13 lock/retirement/inventory/stop/systemd-disable/daemon-reload/receipt-copy/delete/success cases passed\n'

# A completed uninstall receipt is kept for recovery; a later uninstall must
# rotate it instead of being blocked forever. An incomplete receipt still blocks.
for REUSE_STAGE in completed prepared; do
  REUSE_CASE="$TEMP/reuse-$REUSE_STAGE"
  BASE_DIR="$REUSE_CASE/base"; LIB_DIR="$REUSE_CASE/lib"; INSTALL_BIN="$REUSE_CASE/bin/sbm"
  SINGBOX_BIN="$REUSE_CASE/bin/sing-box"; MTP_BIN_PATH="$REUSE_CASE/bin/mtp"
  SYSTEMD_SERVICE_FILE="$REUSE_CASE/units/main"; SYSTEMD_WATCHDOG_SERVICE_FILE="$REUSE_CASE/units/watchdog"
  SYSTEMD_WATCHDOG_TIMER_FILE="$REUSE_CASE/units/timer"; OPENRC_SERVICE_FILE="$REUSE_CASE/units/openrc"
  WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"; LOCK_FILE="$TEMP/external.lock"
  SBM_UNINSTALL_BACKUP_ROOT="$REUSE_CASE/backups"
  MODE=reuse
  mkdir -p "$BASE_DIR" "$LIB_DIR" "$REUSE_CASE/bin" "$REUSE_CASE/units" "$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current"
  printf old >"$BASE_DIR/config"; printf old >"$LIB_DIR/module"
  printf old >"$INSTALL_BIN"; printf old >"$SINGBOX_BIN"; printf old >"$MTP_BIN_PATH"
  printf '%s\n' "$REUSE_STAGE" >"$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current/stage"
  : >"$TEMP/messages"
  if [ "$REUSE_STAGE" = completed ]; then
    uninstall_project || fail completed_backup_blocked_reinstall_uninstall
    [ ! -e "$BASE_DIR" ] || fail completed_backup_reuse_left_files
    [ "$(cat "$SBM_UNINSTALL_BACKUP_ROOT/uninstall-current/stage")" = completed ] || fail completed_backup_new_receipt
    ls -d "$SBM_UNINSTALL_BACKUP_ROOT"/uninstall-prev-* >/dev/null 2>&1 || fail completed_backup_not_archived
  else
    ! uninstall_project || fail incomplete_backup_allowed_uninstall
    [ -f "$BASE_DIR/config" ] || fail incomplete_backup_removed_files
  fi
done
printf 'uninstall-regressions: completed backup rotates, incomplete backup still blocks\n'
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

# Execute generated recovery through real checksum, awk and tar operations.
# Root identity, absolute extraction/source paths, and host service commands are the only boundaries redirected.
RECOVERY_REAL_TAR="$(command -v tar)"
export RECOVERY_REAL_TAR RECOVERY_SOURCE_ROOT="$ROOT"
cat >"$TEMP/recovery-bin/tar" <<'STUB'
#!/bin/sh
if [ "$1" = -xpf ]; then
  printf 'extract\n' >>"$RECOVERY_TEST_EVENTS"
  exec "$RECOVERY_REAL_TAR" -xpf "$2" -C "$RECOVERY_TEST_ROOT"
fi
printf 'inspect\n' >>"$RECOVERY_TEST_EVENTS"
exec "$RECOVERY_REAL_TAR" "$@"
STUB
cat >"$TEMP/recovery-bin/systemctl" <<'STUB'
#!/bin/sh
printf 'systemctl %s\n' "$*" >>"$RECOVERY_TEST_EVENTS"
exit 0
STUB
chmod 0755 "$TEMP/recovery-bin/tar" "$TEMP/recovery-bin/systemctl"
for recovery_case in valid unknown-path traversal bad-checksum runtime-failure; do
  recovery_dir="$TEMP/generated-$recovery_case"
  archive_root="$recovery_dir/archive-root"
  export RECOVERY_TEST_ROOT="$recovery_dir/extracted" RECOVERY_TEST_EVENTS="$recovery_dir/events" RECOVERY_TEST_LOCK="$TEMP/recovery-locks/singbox-manager.lock"
  export RECOVERY_RUNTIME_FAIL=0
  mkdir -p "$archive_root/usr/local/etc/singbox-manager" "$archive_root/usr/local/lib/singbox-manager" "$archive_root/usr/local/bin" "$RECOVERY_TEST_ROOT"
  printf original-config >"$archive_root/usr/local/etc/singbox-manager/config.json"
  printf original-library >"$archive_root/usr/local/lib/singbox-manager/module"
  cat >"$archive_root/usr/local/bin/sbm" <<'FIXTURE'
#!/usr/bin/env bash
source "$RECOVERY_SOURCE_ROOT/lib/service.sh"
node_meta_bulk() { printf 'on\tvless-argo\t18080\ttemp\noff\tvless-argo\t18081\ttemp\n'; }
start_service() {
  [ "$RECOVERY_RUNTIME_FAIL" != 1 ] || return 42
  if flock -n "$RECOVERY_TEST_LOCK" true; then printf 'runtime restore lost external lock\n' >&2; return 91; fi
  touch "$RECOVERY_TEST_ROOT/main-active"
}
stop_service() { rm -f "$RECOVERY_TEST_ROOT/main-active"; }
argo_node_is_running() { [ -e "$RECOVERY_TEST_ROOT/$1-active" ]; }
start_argo_node() { touch "$RECOVERY_TEST_ROOT/$1-active"; }
stop_argo_node() { rm -f "$RECOVERY_TEST_ROOT/$1-active"; }
FIXTURE
  "$RECOVERY_REAL_TAR" -cpf "$recovery_dir/files.tar" -C "$archive_root" usr/local/etc/singbox-manager usr/local/lib/singbox-manager usr/local/bin/sbm
  if [ "$recovery_case" = unknown-path ]; then
    mkdir -p "$archive_root/etc/another-project"
    printf foreign >"$archive_root/etc/another-project/file"
    "$RECOVERY_REAL_TAR" -rpf "$recovery_dir/files.tar" -C "$archive_root" etc/another-project
  elif [ "$recovery_case" = traversal ]; then
    python3 - "$recovery_dir/files.tar" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], 'a') as archive:
    data=b'foreign'
    item=tarfile.TarInfo('usr/local/etc/singbox-manager/../foreign')
    item.size=len(data)
    archive.addfile(item, io.BytesIO(data))
PY
  fi
  sha256_file "$recovery_dir/files.tar" >"$recovery_dir/files.sha256"
  printf '1\n' >"$recovery_dir/service-active"
  printf 'on\n' >"$recovery_dir/argo-active-tags"
  : >"$recovery_dir/otter-active-tags"
  printf 'prepared\n' >"$recovery_dir/stage"
  : >"$RECOVERY_TEST_EVENTS"
  python3 - "$txn/recover.sh" "$recovery_dir/recover.sh" "$TEMP/recovery-locks" <<'PY'
from pathlib import Path
import sys
source=Path(sys.argv[1]).read_text()
source=source.replace('/run/lock', sys.argv[3]).replace('source /usr/local/bin/sbm', 'source "$RECOVERY_TEST_ROOT/usr/local/bin/sbm"')
Path(sys.argv[2]).write_text(source)
PY
  [ "$recovery_case" != bad-checksum ] || printf corrupt >>"$recovery_dir/files.tar"
  [ "$recovery_case" != runtime-failure ] || export RECOVERY_RUNTIME_FAIL=1
  recovery_rc=0
  PATH="$TEMP/recovery-bin:$PATH" bash "$recovery_dir/recover.sh" >"$recovery_dir/output" 2>&1 || recovery_rc=$?
  if [ "$recovery_case" = valid ]; then
    [ "$recovery_rc" = 0 ] || { cat "$recovery_dir/output" >&2; fail generated_valid_recovery; }
    [ "$(cat "$recovery_dir/stage")" = restored ] || fail generated_missing_restored_stage
    [ "$(cat "$RECOVERY_TEST_ROOT/usr/local/etc/singbox-manager/config.json")" = original-config ] || fail generated_config_not_restored
    [ -e "$RECOVERY_TEST_ROOT/main-active" ] && [ -e "$RECOVERY_TEST_ROOT/on-active" ] && [ ! -e "$RECOVERY_TEST_ROOT/off-active" ] || fail generated_runtime_active_set
  else
    [ "$recovery_rc" != 0 ] || fail "$recovery_case unexpected generated success"
    [ "$(cat "$recovery_dir/stage")" = prepared ] || fail "$recovery_case false restored stage"
    if [ "$recovery_case" != runtime-failure ]; then
      ! grep -qx extract "$RECOVERY_TEST_EVENTS" || fail "$recovery_case extracted untrusted archive"
      [ ! -e "$RECOVERY_TEST_ROOT/usr/local/bin/sbm" ] || fail "$recovery_case wrote installation"
    else
      grep -qx extract "$RECOVERY_TEST_EVENTS" || fail generated_runtime_failure_not_exercised
    fi
    if [ "$recovery_case" = bad-checksum ]; then [ ! -s "$RECOVERY_TEST_EVENTS" ] || fail bad_checksum_inspected_archive; fi
  fi
  if ! flock -n "$RECOVERY_TEST_LOCK" true; then fail "$recovery_case leaked recovery lock"; fi
  printf 'PASS generated recovery %s\n' "$recovery_case"
done
printf 'uninstall-regressions: generated bash recovery validates checksum/allowlist, extracts real tar, restores exact active set under lock, and rejects failure without false success\n'
