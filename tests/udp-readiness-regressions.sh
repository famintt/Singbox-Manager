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
printf 'UDP_SS_LOCAL_ENDPOINT_REGRESSIONS_PASS\n'

