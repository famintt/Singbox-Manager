#!/usr/bin/env bash
# shellcheck disable=SC1091
set -eEuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d /tmp/sbm-sni-probe.XXXXXX)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib" SBM_TEST_MODE=1
source "$ROOT_DIR/lib/env.sh"
source "$ROOT_DIR/lib/cli-add.sh"
sni_candidates() { printf '%s\n' failed.example fast.example; }
curl() {
  case "$*" in
    *failed.example*) printf '0.000000'; return 22 ;;
    *fast.example*) printf '0.250000\t2'; return 0 ;;
    *) return 2 ;;
  esac
}
result="$(detect_sni_best)"
[ "$result" = fast.example ] || { printf 'expected fast.example, got %s\n' "$result" >&2; exit 1; }
printf 'sni-probe: 1 scenario passed\n'
