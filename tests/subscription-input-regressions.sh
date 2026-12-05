#!/usr/bin/env bash
# Explicit subscription aliases must fail before installer or publisher effects.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
BASE_DIR="$TEMP/state"; LIB_DIR="$TEMP/lib"; SBM_TEST_MODE=1
source "$ROOT/sb.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
auto_has_node_env() { return 0; }
auto_collect_specs() { return 1; }
init_storage() { printf '%s' "$sub_machine" >"$TEMP/storage-called"; }
sub_build_file() { touch "$TEMP/build-called"; return 1; }
sub_mode() { printf worker; }
sub_worker_base() { printf https://backend.invalid; }
sub_worker_token() { printf synthetic-write; }
sub_token_is_split() { return 0; }
sub_machine_id() { touch "$TEMP/identity-called"; return 1; }
sub_enabled() { return 0; }
sub_report_lock_acquire() { touch "$TEMP/report-lock-called"; return 1; }
for invalid in 'My Node!' 'route/path' '-start' '机器名' $'node\n' "$(printf '%065d' 0)"; do
  sub_machine="$invalid"
  if auto_install ins; then fail invalid_installer_accepted; fi
  [ ! -e "$TEMP/storage-called" ] || fail invalid_installer_wrote_storage
  if sub_start; then fail invalid_start_accepted; fi
  [ ! -e "$TEMP/build-called" ] || fail invalid_start_built_content
  if ensure_sub; then fail invalid_ensure_accepted; fi
  [ ! -e "$TEMP/build-called" ] || fail invalid_ensure_built_content
  if sub_report; then fail invalid_report_accepted; fi
  [ ! -e "$TEMP/identity-called" ] || fail invalid_report_allocated_identity
  if sub_report_substore; then fail invalid_substore_accepted; fi
  [ ! -e "$TEMP/report-lock-called" ] || fail invalid_substore_created_lock
done
sub_machine=Node-01-East
if (auto_install ins); then fail specs_failure_accepted; fi
[ "$(cat "$TEMP/storage-called")" = node-01-east ] || fail normalization_after_storage
rm "$TEMP/storage-called"
sub_machine=Node-01-East
sub_machine_preflight
[ "$sub_machine" = node-01-east ] || fail normalization_not_retained
[ "$(sub_machine)" = node-01-east ] || fail route_changed
sub_machine=''
sub_machine_preflight
[ ! -e "$TEMP/identity-called" ] || fail empty_preflight_allocated_identity
printf 'subscription-input-regressions: 6 invalid aliases blocked before storage/build/identity, lowercase normalization before installation, empty alias read-only\n'
