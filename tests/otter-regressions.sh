#!/usr/bin/env bash
# Retired protocol metadata must never reactivate sidecars or consume local budgets.
# shellcheck disable=SC1090,SC1091,SC2034,SC2317
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
export BASE_DIR="$TEMP/state" LIB_DIR="$TEMP/lib" SBM_TEST_MODE=1
source "$ROOT/lib/env.sh"
for module in io storage settings network resources service; do source "$ROOT/lib/$module.sh"; done
init_storage
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected <$1>, got <$2>"; }
printf '%s\n' '{"legacy":{"protocol":"otter","port":1080},"on":{"protocol":"vless-argo","port":1081},"off":{"protocol":"vless-argo","port":1082}}' >"$NODES_FILE"
service_is_running() { [ -e "$TEMP/main-active" ]; }
argo_node_is_running() { [ -e "$TEMP/$1-active" ]; }
stop_service() { rm -f "$TEMP/main-active"; }
start_service() { touch "$TEMP/main-active"; }
stop_argo_node() { [ "$1" != legacy ] || fail retired_tunnel_stopped; rm -f "$TEMP/$1-active"; }
start_argo_node() { [ "$1" != legacy ] || fail retired_tunnel_started; touch "$TEMP/$1-active"; }
touch "$TEMP/on-active"
capture_service_runtime_state "$TEMP/snapshot"
[ ! -e "$TEMP/snapshot/otter-active-tags" ] || fail retired_runtime_snapshot
# Old snapshots may still contain this file; restoring them must ignore it.
printf 'legacy\n' >"$TEMP/snapshot/otter-active-tags"
touch "$TEMP/main-active" "$TEMP/off-active"
rm "$TEMP/on-active"
restore_service_runtime_state "$TEMP/snapshot"
[ ! -e "$TEMP/main-active" ] && [ ! -e "$TEMP/off-active" ] && [ -e "$TEMP/on-active" ] || fail active_set_changed
printf 'PASS legacy snapshot does not reactivate retired protocol\n'
effective_memory_kb() { printf 524288; }
sub_enabled() { return 1; }
resource_other_manager_counts() { RESOURCE_OTHER_CORE_COUNT=0 RESOURCE_OTHER_ARGO_COUNT=0 RESOURCE_OTHER_AUX_COUNT=0 RESOURCE_OTHER_SUB_MB=0; }
jq 'del(.legacy)' "$NODES_FILE" >"$TEMP/nodes"; mv "$TEMP/nodes" "$NODES_FILE"
before="$(compute_go_mem_limit_mb core)"
jq '.legacy = {protocol:"otter",port:1080}' "$NODES_FILE" >"$TEMP/nodes"; mv "$TEMP/nodes" "$NODES_FILE"
eq "$before" "$(compute_go_mem_limit_mb core)" retired_local_budget
printf 'PASS retired metadata does not allocate local sidecar memory\n'
printf 'otter-regressions: 2 retirement runtime scenarios passed\n'
