#!/usr/bin/env bash
# Local fixtures only. No host accounts, services, firewall or network are changed.
set -eEuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "$ROOT/lib/io.sh"
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { :; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
timeout() {
  [ "$1:$2" = -k:2 ] || return 91
  printf '%s\n' "$3" >>"$TMP/budgets"
  shift 3; "$@"
}
curl() {
  printf 'curl:%s\n' "$*" >>"$TMP/calls"
  case "$MODE" in
    exhaust) SECONDS=$((SECONDS + 6)); return 28 ;;
    fallback) SECONDS=$((SECONDS + 2)); return 22 ;;
    mirrors) SECONDS=$((SECONDS + 1)); return 22 ;;
  esac
  while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then printf new >"$2"; return 0; fi; shift; done
}
wget() {
  printf 'wget:%s\n' "$*" >>"$TMP/calls"
  if [ "$MODE" = mirrors ]; then SECONDS=$((SECONDS + 1)); return 8; fi
  printf fallback >"$2"
}
reset() { : >"$TMP/calls"; : >"$TMP/budgets"; printf old >"$TMP/out"; }
reset; MODE=success; SBM_DOWNLOAD_TIMEOUT=5 download_file https://fixture.invalid "$TMP/out"
[ "$(cat "$TMP/out")" = new ] || fail success
reset; MODE=fallback; (SBM_DOWNLOAD_TIMEOUT=5 download_file https://fixture.invalid "$TMP/out")
mapfile -t budget <"$TMP/budgets"
[ "${budget[0]}" = 5 ] && [ "${budget[1]}" -le 3 ] || fail 'fallback reset budget'
reset; MODE=exhaust
if (SBM_DOWNLOAD_TIMEOUT=5 download_file_multi "$TMP/out" https://a.invalid https://b.invalid); then fail exhaustion; fi
[ "$(cat "$TMP/out")" = old ] && [ "$(wc -l <"$TMP/calls")" = 1 ] || fail 'failed download altered old file or tried another source'
reset; MODE=mirrors
if (SBM_DOWNLOAD_TIMEOUT=3 download_file_multi "$TMP/out" https://a.invalid https://b.invalid https://c.invalid); then fail mirrors; fi
mapfile -t budget <"$TMP/budgets"
[ "${#budget[@]}" = 3 ] && [ "${budget[*]}" = '3 2 1' ] || fail 'mirrors reset total deadline'
for invalid in 0 -1 01 nope '1;touch bad'; do
  reset
  if SBM_DOWNLOAD_TIMEOUT="$invalid" download_file https://fixture.invalid "$TMP/out"; then fail invalid; fi
  [ ! -s "$TMP/calls" ] || fail 'invalid budget invoked tool'
done
source "$ROOT/lib/resources.sh"
RESOURCE_DISABLE_OTHER_MANAGERS=1
source "$ROOT/lib/service.sh"
effective_memory_kb() { printf 131072; }
manager_env_or_setting() { printf 0; }
node_meta_bulk() { printf 'a\tvless-argo\t1000\ttemp\nb\tvless-argo\t1001\ttemp\nc\tvless-argo\t1002\ttemp\nd\tvless-argo\t1003\ttemp\n'; }
NODES_FILE="$TMP/nodes"; touch "$NODES_FILE"
if compute_go_mem_limit_mb >/dev/null; then fail '128MB accepted four underbudget tunnels'; fi
node_meta_bulk() { printf 'a\tvless-argo\t1000\ttemp\n'; }
core="$(compute_go_mem_limit_mb core)"; argo="$(compute_go_mem_limit_mb argo)"
[ "$core" -ge 24 ] && [ "$argo" -ge 16 ] && [ "$((core + argo + 32))" -le 128 ] || fail aggregation
systemd_available() { return 0; }
SERVICE_NAME=fixture
systemctl() { return 1; }
case "$(service_state)" in 未知*) ;; *) fail 'query failure reported stopped' ;; esac
printf 'upgrade-regressions: download deadline/atomicity, aggregate budget and unknown service passed\n'
