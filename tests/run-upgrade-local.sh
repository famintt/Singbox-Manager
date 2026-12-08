#!/usr/bin/env bash
set -eEuo pipefail
cd "$(dirname "$0")/.."
for file in lib/*.sh sb.sh mtp.sh install.sh scripts/*.sh tests/*.sh; do bash -n "$file"; done
bash tests/audit-resources.sh
bash tests/resource-stack-regressions.sh
bash tests/upgrade-regressions.sh
bash tests/uninstall-regressions.sh
bash tests/permissions-regressions.sh
bash tests/otter-regressions.sh
bash tests/otter-config-regressions.sh
if [ "$EUID" -eq 0 ]; then bash tests/otter-retirement.sh; else printf 'SKIP otter-retirement: root required\n'; fi
bash tests/quic-performance-regressions.sh
bash tests/tuning-regressions.sh
bash tests/sni-regressions.sh
bash tests/watchdog-runtime-regressions.sh
bash tests/udp-readiness-regressions.sh
bash tests/argo-publication-regressions.sh
bash tests/dependency-regressions.sh
bash tests/subscription-input-regressions.sh
python3 tests/cloudflared-regressions.py
bash tests/admin-regressions.sh
bash tests/config-regressions.sh
bash tests/runtime-transactions.sh
bash tests/update-transactions.sh
bash tests/delete-transactions.sh
bash tests/subscription-regressions.sh
bash tests/smoke.sh
node tests/frontend-regressions.cjs
