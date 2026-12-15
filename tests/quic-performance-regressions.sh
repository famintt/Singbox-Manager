#!/usr/bin/env bash
# Offline protocol defaults and persistence; real schema is checked by accept-1.14.0.sh.
set -eEuo pipefail
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
export BASE_DIR="$TEMP/state" LIB_DIR="$TEMP/lib" SOURCE_ROOT="$ROOT" SBM_TEST_MODE=1
source "$ROOT/lib/env.sh"
sbm_load_all
init_storage
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
effective_memory_kb() { printf '%s' "$TEST_MEMORY"; }
for tuple in '65536 4194304 8388608' '262144 8388608 33554432' '524288 16777216 67108864' '1048576 33554432 67108864'; do
  read -r TEST_MEMORY stream connection <<<"$tuple"
  [ "$(render_quic_windows)" = "$stream $connection" ] || fail window_tier
done
printf '%s\n' '{"tuic":{"protocol":"tuic-v5","name":"fixture","port":10443},"hy2":{"protocol":"hy2","name":"fixture","port":11443}}' >"$NODES_FILE"
printf '%s\n' '{"tuic":{"uuid":"00000000-0000-4000-8000-000000000001","password":"fixture"},"hy2":{"password":"fixture"}}' >"$SECRETS_FILE"
TEST_MEMORY=524288
render_inbound_for_tag tuic | jq -e '.zero_rtt_handshake and .congestion_control=="bbr" and .stream_receive_window==16777216 and .connection_receive_window==67108864' >/dev/null || fail tuic_defaults
tuic_zero_rtt=0 settings_persist_environment tuic_zero_rtt
render_inbound_for_tag tuic | jq -e '.zero_rtt_handshake==false' >/dev/null || fail persisted_zero_rtt_disable
tuic_zero_rtt=1 render_inbound_for_tag tuic | jq -e '.zero_rtt_handshake==true' >/dev/null || fail zero_rtt_override
render_inbound_for_tag hy2 | jq -e '(has("up_mbps")|not) and (has("down_mbps")|not) and .stream_receive_window==16777216' >/dev/null || fail hy2_implicit_ceiling
jq '.hy2 += {up_mbps:400,down_mbps:800}' "$NODES_FILE" >"$TEMP/nodes"
mv "$TEMP/nodes" "$NODES_FILE"
render_inbound_for_tag hy2 | jq -e '.up_mbps==400 and .down_mbps==800' >/dev/null || fail explicit_bandwidth
TEST_MEMORY=65536
render_inbound_for_tag tuic | jq -e '.stream_receive_window==4194304 and .connection_receive_window==8388608' >/dev/null || fail direct_render_rechecks_memory
TEST_MEMORY=1048576
for tag in tuic hy2; do
  render_inbound_for_tag "$tag" | jq -e '.stream_receive_window==33554432 and .connection_receive_window==67108864' >/dev/null || fail large_host_stream_window
done
effective_memory_kb() { printf 'probe\n' >>"$TEMP/memory-probes"; printf '%s' "$TEST_MEMORY"; }
SINGBOX_BIN="$TEMP/no-core" render_config >/dev/null
[ "$(wc -l <"$TEMP/memory-probes")" -eq 1 ] || fail repeated_capacity_probe
jq 'with_entries(select(.value.protocol != "tuic-v5" and .value.protocol != "hy2"))' "$NODES_FILE" >"$TEMP/nodes"
mv "$TEMP/nodes" "$NODES_FILE"
: >"$TEMP/memory-probes"
SINGBOX_BIN="$TEMP/no-core" render_config >/dev/null
[ ! -s "$TEMP/memory-probes" ] || fail unnecessary_capacity_probe
(
  ensure_singbox_ready() { :; }
  generate_tag() { printf interactive-hy; }
  prompt_port() { printf 11443; }
  prompt_with_default() { printf fixture; }
  prompt_optional_value() {
    case "$1" in
    上行*) printf '%s' "${TEST_UP:-}" ;;
    下行*) printf '%s' "${TEST_DOWN:-}" ;;
    *) printf fixture-password ;;
    esac
  }
  prompt_tls_sni() { printf node.example; }
  prompt_certificate_bundle() { printf 'self-signed|fixture.crt|fixture.key'; }
  acquire_lock() { :; }; release_lock() { :; }
  render_config() { :; }; reload_service() { :; }; sanitize_permissions() { :; }
  save_node_bundle() { printf '%s' "$2" >"$TEMP/interactive.json"; }
  add_hy2 >/dev/null
  jq -e '(has("up_mbps") | not) and (has("down_mbps") | not)' "$TEMP/interactive.json" >/dev/null || fail interactive_implicit_ceiling
  TEST_UP=008 TEST_DOWN=800 add_hy2 >/dev/null
  jq -e '.up_mbps == 8 and .down_mbps == 800' "$TEMP/interactive.json" >/dev/null || fail interactive_explicit_bandwidth
)
printf 'quic-performance-regressions: memory windows, 0-RTT persistence and explicit bandwidth preserved\n'
