#!/usr/bin/env bash
# Synthetic curl results only; SNI selection must require a completed handshake.
# shellcheck disable=SC1091,SC2317
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/cli-add.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
sni_candidates() { printf '%s\n' failed.example failed-after-tls.example zero.example slow.example fast.example malformed.example; }
curl() {
  if [ "${ALL_FAIL:-0}" = 1 ]; then printf '0.000000'; return 7; fi
  if [ "${ALL_ZERO:-0}" = 1 ]; then printf '0.000000'; return 0; fi
  case "${@: -1}" in
    https://failed.example) printf '0.000000'; return 7 ;;
    https://failed-after-tls.example) printf '0.001000'; return 22 ;;
    https://zero.example) printf '0.000000' ;;
    https://slow.example) printf '0.250000' ;;
    https://fast.example) printf '0.050000' ;;
    https://malformed.example) printf 'not-a-time' ;;
    *) return 99 ;;
  esac
}
[ "$(detect_sni_best)" = fast.example ] || fail selected_failed_or_incomplete_handshake
if ALL_FAIL=1 detect_sni_best; then fail accepted_all_failed_candidates; fi
if ALL_ZERO=1 detect_sni_best; then fail accepted_zero_handshake_time; fi
printf 'sni-regressions: successful positive TLS timing, failed requests and incomplete handshakes passed\n'
