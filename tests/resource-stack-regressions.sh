#!/usr/bin/env bash
# Synthetic state only: multiple installed managers share one memory pool.
# shellcheck disable=SC2218  # resource_other_manager_counts is sourced first, then overridden for the small-host fixture below.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/resources.sh"
source "$ROOT/lib/service.sh"
TEMP="$(mktemp -d)"; trap 'rm -rf -- "$TEMP"' EXIT
RESOURCE_MANAGER_STATE_ROOT="$TEMP"
NODES_FILE="$TEMP/singbox-manager/nodes.json"
mkdir -p "$TEMP"/{singbox,mihomo,xray}-manager
printf '{}\n' >"$NODES_FILE"
printf '%s\n' '{"snell":{"protocol":"snell"},"tuic":{"protocol":"tuic-v5"},"otter":{"protocol":"otter"}}' >"$TEMP/mihomo-manager/nodes.json"
printf '%s\n' '{"hy":{"protocol":"hy2"},"argo":{"protocol":"vless-argo"}}' >"$TEMP/xray-manager/nodes.json"
RESOURCE_DISABLE_OTHER_MANAGERS=0
resource_other_manager_counts
[ "$RESOURCE_OTHER_CORE_COUNT:$RESOURCE_OTHER_ARGO_COUNT:$RESOURCE_OTHER_AUX_COUNT:$RESOURCE_OTHER_SUB_MB" = 2:1:3:16 ]
effective_memory_kb() { printf 524288; }
node_meta_bulk() { printf 'a\tvless-argo\t12000\ttemp\n'; }
sub_enabled() { return 1; }
print_err() { printf '%s\n' "$*" >&2; }
core="$(compute_go_mem_limit_mb core)"; argo="$(compute_go_mem_limit_mb argo)"
[ "$core" -ge 24 ] && [ "$argo" -ge 16 ]
[ "$((core * 3 + argo * 2 + 128 + 16 + 3 * 16))" -le 512 ]

RESOURCE_DISABLE_OTHER_MANAGERS=1
resource_other_manager_counts
[ "$RESOURCE_OTHER_CORE_COUNT:$RESOURCE_OTHER_ARGO_COUNT:$RESOURCE_OTHER_AUX_COUNT" = 0:0:0 ]
# Small host (122MiB) co-hosting another manager: one core plus one Argo tunnel
# must still be accepted, with GOMEMLIMIT floors of 16MiB/12MiB.
print_warn() { :; }
effective_memory_kb() { printf 124928; }
node_meta_bulk() { printf 'a\tvless-argo\t12000\ttemp\n'; }
resource_other_manager_counts() { RESOURCE_OTHER_CORE_COUNT=1; RESOURCE_OTHER_ARGO_COUNT=1; RESOURCE_OTHER_AUX_COUNT=1; RESOURCE_OTHER_SUB_MB=8; }
core="$(compute_go_mem_limit_mb core)"; argo="$(compute_go_mem_limit_mb argo)"
[ "$core" -ge 16 ] && [ "$argo" -ge 12 ]
[ "$((core * 2 + argo + 32 + 8 + 16))" -le 128 ]
printf 'resource-stack: protocol ownership, cross-manager capacity and isolated fixture passed\n'
