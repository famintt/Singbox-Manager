#!/usr/bin/env bash
set -eEuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/argo.sh"
wait_for_trycloudflare_domain() { printf 'delayed.trycloudflare.com'; }
checks=0
argo_domain_resolvable() { checks=$((checks + 1)); [ "$checks" -ge 3 ]; }
print_warn() { :; }
sleep() { SECONDS=$((SECONDS + 5)); }
result="$(wait_for_trycloudflare_domain_verified /unused 60 0)"
[ "$result" = delayed.trycloudflare.com ]
checks=0
argo_domain_resolvable() { checks=$((checks + 1)); return 1; }
if wait_for_trycloudflare_domain_verified /unused 1 0 >/dev/null; then exit 1; fi
printf 'ARGO_DNS_PUBLICATION_WAIT_REGRESSIONS_PASS\n'

