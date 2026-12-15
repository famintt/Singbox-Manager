#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
export BASE_DIR="$TEMP/state" LIB_DIR="$TEMP/lib" CLOUDFLARED_BIN="$TEMP/cloudflared" SBM_TEST_MODE=1
source "$ROOT/sb.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
printf old >"$TEMP/original"
acquire_lock() { printf lock >>"$TEMP/events"; }
release_lock() { printf release >>"$TEMP/events"; }
auto_has_node_env() { return 0; }
auto_collect_specs() { printf 'vless-argo 18080\n'; }
auto_argo_requested() { return 0; }
ensure_singbox_ready() { touch "$TEMP/core-touched"; }
backup_state() { touch "$TEMP/snapshot-touched"; return 1; }
install_cloudflared_bin() { printf download >>"$TEMP/events"; return 1; }
if auto_install ins; then fail failed_download_accepted; fi
[ ! -e "$TEMP/core-touched" ] && [ ! -e "$TEMP/snapshot-touched" ] || fail late_dependency
[ "$(cat "$TEMP/events")" = lockdownloadrelease ] || fail lock_cleanup
install_cloudflared_bin() { printf '#!/bin/sh\nexit 0\n' >"$CLOUDFLARED_BIN"; chmod 0755 "$CLOUDFLARED_BIN"; }
ensure_argo_dependency || fail install
install_cloudflared_bin() { fail unnecessary_reinstall; }
ensure_argo_dependency || fail installed_dependency
printf 'dependency-regressions: first-use Argo failure precedes core/snapshot mutations, lock released, existing binary retained\n'
# An idle dependency can belong to a stopped sibling manager; never infer ownership from /proc.
argo_required() { return 1; }
previous="$(sha256_file "$CLOUDFLARED_BIN")"
cleanup_unused_cloudflared
[ "$previous" = "$(sha256_file "$CLOUDFLARED_BIN")" ] || fail idle_shared_dependency_removed
printf 'dependency-regressions: shared cloudflared retained with no local Argo or running tunnel\n'
(
  systemd_available() { return 1; }
  openrc_available() { return 1; }
  command_exists() { [ "$1" != "${missing_tool:-none}" ]; }
  apk() { [ "$*" = 'info -e gcompat' ] && [ -e "$TEMP/gcompat" ]; }
  pkg_install() { printf '%s\n' "$*" >>"$TEMP/installed"; [ "$*" = gcompat ] && touch "$TEMP/gcompat"; }
  if verify_runtime_prereqs 2>/dev/null; then fail alpine_missing_gcompat; fi
  ensure_dependencies || fail alpine_runtime_install
  ensure_dependencies || fail alpine_already_provisioned
  [ "$(cat "$TEMP/installed")" = gcompat ] || fail alpine_duplicate_install
  if missing_tool=setpriv deps_present; then fail missing_setpriv; fi
)
printf 'dependency-regressions: Alpine compatibility runtime and non-systemd setpriv checked\n'
