#!/usr/bin/env bash
# Synthetic curl results only; SNI selection must require a completed handshake.
# shellcheck disable=SC1091,SC2317
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/cli-add.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
sni_candidates() { printf '%s\n' failed.example failed-after-tls.example zero.example slow.example fast.example malformed.example http1.example; }
curl() {
  [[ " $* " == *' --head '* && "$*" == *'%{http_version}'* ]] || return 98
  if [ "${ALL_FAIL:-0}" = 1 ]; then printf '0.001000\t2'; return 7; fi
  if [ "${ALL_ZERO:-0}" = 1 ]; then printf '0.000000\t2'; return 0; fi
  case "${@: -1}" in
    https://failed.example) printf '0.000000\t2'; return 7 ;;
    https://failed-after-tls.example) printf '0.001000\t2'; return 22 ;;
    https://zero.example) printf '0.000000\t2' ;;
    https://slow.example) printf '0.250000\t2' ;;
    https://fast.example) printf '0.050000\t2' ;;
    https://malformed.example) printf 'not-a-time\t2' ;;
    https://http1.example) printf '0.001000\t1.1' ;;
    *) return 99 ;;
  esac
}
[ "$(detect_sni_best)" = fast.example ] || fail selected_failed_or_incomplete_handshake
if ALL_FAIL=1 detect_sni_best; then fail accepted_all_failed_candidates; fi
if ALL_ZERO=1 detect_sni_best; then fail accepted_zero_handshake_time; fi
source "$ROOT/lib/settings.sh"
source "$ROOT/lib/fmt.sh"
source "$ROOT/lib/node-auto.sh"
calls="$(mktemp)"
trap 'rm -f -- "$calls"' EXIT
DEFAULT_TLS_SERVER=tls.example DEFAULT_REALITY_SERVER=reality.example
print_info() { :; }; print_warn() { :; }
detect_sni_best() { printf '%s\n' probe >>"$calls"; [ "${NO_RESULT:-0}" = 0 ] || return 1; printf '%s' "$BEST"; }
export BEST=fast.example vl_sni=auto tu_sni=auto any_sni=auto hy_sni=auto
auto_resolve_sni 'socks5 1234'
[ ! -s "$calls" ] || fail probed_disabled_protocols
auto_resolve_sni 'tuic-v5 1234' 'vless-reality 1235' 'hy2 1236' 'anytls 1237'
[ "$(wc -l <"$calls")" -eq 1 ] || fail repeated_probe
[ "$ENV_TU_SNI:$ENV_VL_SNI:$ENV_HY_SNI:$ENV_ANY_SNI" = fast.example:fast.example:fast.example:fast.example ] || fail shared_selection
BEST=new.example auto_resolve_sni 'vless-reality 1235' 'hy2 1236'
[ "$ENV_VL_SNI:$ENV_HY_SNI" = new.example:new.example ] || fail stale_sni
NO_RESULT=1 auto_resolve_sni 'hy2 1236' 'vless-reality 1235'
[ "$ENV_VL_SNI:$ENV_HY_SNI" = reality.example:tls.example ] || fail fallback_sni
cert=custom any_sni=explicit.example auto_resolve_sni 'tuic-v5 1234' 'anytls 1237'
[ "$ENV_TU_SNI:$ENV_ANY_SNI" = tls.example:explicit.example ] || fail custom_sni
[ "$(wc -l <"$calls")" -eq 3 ] || fail unexpected_probe
printf 'sni-regressions: successful positive TLS timing, failed requests and incomplete handshakes passed\n'
