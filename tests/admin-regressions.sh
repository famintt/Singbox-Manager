#!/usr/bin/env bash
# Read-only diagnostics and durable update phases, without services or network.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
export BASE_DIR="$TEMP/empty" LIB_DIR="$TEMP/lib" SINGBOX_BIN="$TEMP/missing" CLOUDFLARED_BIN="$TEMP/missing-cf"
if ROOT="$ROOT" bash -c 'set -- doctor; SBM_TEST_MODE=1; source "$ROOT/sb.sh"; require_root() { :; }; main doctor' >"$TEMP/doctor.log" 2>&1; then fail empty_doctor_passed; fi
grep -q doctor "$TEMP/doctor.log" || fail doctor_not_executed
[ ! -e "$BASE_DIR" ] || fail doctor_created_state
mkdir -p "$BASE_DIR/.auto-transaction"
printf broken >"$BASE_DIR/nodes.json"; touch "$BASE_DIR/.auto-transaction/ready"
before="$(find "$BASE_DIR" -printf '%p %m %s %T@\n' | sort; sha256sum "$BASE_DIR/nodes.json")"
if ROOT="$ROOT" bash -c 'set -- doctor; SBM_TEST_MODE=1; source "$ROOT/sb.sh"; require_root() { :; }; main doctor' >"$TEMP/pending.log" 2>&1; then fail pending_doctor_passed; fi
after="$(find "$BASE_DIR" -printf '%p %m %s %T@\n' | sort; sha256sum "$BASE_DIR/nodes.json")"
[ "$before" = "$after" ] || fail doctor_changed_pending_state
grep -q '只读诊断未执行恢复' "$TEMP/pending.log" || fail doctor_implicit_recovery
source "$ROOT/lib/install.sh"
SCRIPT_VERSION=2.3.0
print_err() { :; }; print_info() { :; }; print_warn() { :; }
acquire_lock() { :; }; release_lock() { :; }
latest_release_tag() { fail unexpected_network; }
update_script() { printf '%s\n' "$1" >"$TEMP/update-attempt"; return 1; }
install_core() { printf core >>"$TEMP/core-attempt"; return 1; }
write_update_stage code_pending v2.4.0
[ "$(stat -c %a "$BASE_DIR/.update-stage")" = 600 ] || fail receipt_mode
if update_all; then fail update_failure_accepted; fi
[ "$(cat "$TEMP/update-attempt")" = v2.4.0 ] || fail code_stage_not_retried
[ "$(read_update_stage)" = 'code_pending|v2.4.0' ] || fail lost_pending_code
rm "$TEMP/update-attempt"
write_update_stage code_committed_core_pending v2.4.0
if update_all; then fail core_failure_accepted; fi
[ ! -e "$TEMP/update-attempt" ] || fail committed_code_repeated
printf 'stage=core_pending\nversion=$(touch bad)\n' >"$BASE_DIR/.update-stage"
if read_update_stage; then fail invalid_receipt_accepted; fi
[ ! -e bad ] || fail evaluated_receipt
printf 'admin-regressions: doctor leaves empty/corrupt/pending state unchanged; code/core continuation and invalid receipt passed\n'
