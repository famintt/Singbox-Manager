#!/usr/bin/env bash
set -eEuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/network.sh"
command_exists() { [ "$1" = ss ]; }
ss() { printf '%s\n' "$SS_FIXTURE"; }
SS_FIXTURE='UNCONN 0 0 0.0.0.0:35206 0.0.0.0:*'
udp_port_binding_alive 35206
if udp_port_binding_alive 35207; then exit 1; fi
SS_FIXTURE='UNCONN 0 0 [::]:35206 [::]:*'
udp_port_binding_alive 35206
SS_FIXTURE='udp UNCONN 0 0 *:35206 *:*'
udp_port_binding_alive 35206
SS_FIXTURE='UNCONN 0 0 0.0.0.0:10000 127.0.0.1:35206'
if udp_port_binding_alive 35206; then exit 1; fi

# Watchdog health inventory should need one bulk read, never per-node jq calls.
NODES_FILE="$(mktemp)"
trap 'rm -f -- "$NODES_FILE"' EXIT
node_meta_bulk() {
  printf 'read\n' >>"$NODES_FILE"
  printf 'tcp1\tvless-reality\t35206\t\nudp1\thy2\t35207\t\n'
}
node_value() { printf 'unexpected per-node lookup\n' >&2; return 99; }
iter_node_tags() { printf 'unexpected tag traversal\n' >&2; return 99; }
probe_tcp_port() { [ "$2" = 35206 ]; }
SS_FIXTURE='UNCONN 0 0 0.0.0.0:35207 0.0.0.0:*'
[ "$(tcp_probeable_node_count)" = 1 ]
SBM_PROBE_PARALLEL=0 any_node_port_alive
any_udp_port_bound
: >"$NODES_FILE"
SBM_PROBE_PARALLEL=0 singbox_probe_status
[ "$(wc -l <"$NODES_FILE")" -eq 1 ]
source "$ROOT_DIR/lib/service.sh"
print_ok() { :; }
await_tcp_ports() { [ "$2" = 35206 ]; }
verify_data_plane_ready
[ "$(wc -l <"$NODES_FILE")" -eq 2 ]
node_meta_bulk() { return 1; }
if verify_data_plane_ready; then exit 1; fi
printf 'UDP_SS_LOCAL_ENDPOINT_REGRESSIONS_PASS\n'

