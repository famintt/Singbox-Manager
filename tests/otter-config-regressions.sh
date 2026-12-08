#!/usr/bin/env bash
# Retired settings remain inert; supported HY2 generation keeps its prior coverage.
# shellcheck disable=SC1090,SC1091,SC2034,SC2317
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
BASE_DIR="$TEMP/state"; LIB_DIR="$TEMP/lib"; SBM_TEST_MODE=1
for module in env io fmt storage settings node-auto; do source "$ROOT/lib/$module.sh"; done
init_storage
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected <$1>, got <$2>"; }
settings_schema | jq -e 'has("ot_quic_window") | not' >/dev/null || fail retired_setting_schema
ot_quic_window=high tuic_zero_rtt=0 settings_persist_environment
jq -e '(has("ot_quic_window") | not) and .tuic_zero_rtt == "0"' "$SETTING_FILE" >/dev/null || fail retired_setting_persisted
# Existing unknown settings are retained as inert data instead of destroyed.
printf '%s\n' '{"ot_quic_window":"legacy-value"}' >"$SETTING_FILE"
ot_quic_window=high tuic_zero_rtt=1 settings_persist_environment
jq -e '.ot_quic_window == "legacy-value" and .tuic_zero_rtt == "1"' "$SETTING_FILE" >/dev/null || fail legacy_setting_overwritten
printf 'PASS retired setting excluded from schema and environment persistence\n'
generate_tag() { printf 'generated-%s\n' "$1"; }
auto_save_node() { printf '%s\n' "$2" >"$TEMP/$1.node.json"; printf '%s\n' "$3" >"$TEMP/$1.secret.json"; }
auto_cert_bundle() { printf 'self|%s/cert.pem|%s/key.pem' "$TEMP" "$TEMP"; }
ENV_HY_SNI=example.com; auto_add_hy2 11443 >/dev/null || fail unaffected_hy2
eq hy2 "$(jq -r .protocol "$TEMP/generated-hy2.node.json")" unaffected_protocol
jq -e '(has("up_mbps") | not) and (has("down_mbps") | not)' "$TEMP/generated-hy2.node.json" >/dev/null || fail implicit_hy2_ceiling
up_mbps=008 down_mbps=800 auto_add_hy2 11444 >/dev/null || fail explicit_hy2_bandwidth
jq -e '.up_mbps == 8 and .down_mbps == 800' "$TEMP/generated-hy2.node.json" >/dev/null || fail normalized_hy2_bandwidth
jq -e 'has("otter_quic_window") | not' "$TEMP/generated-hy2.node.json" >/dev/null || fail leaked_profile
printf 'otter-config-regressions: retired settings and unaffected HY2 passed\n'
