#!/usr/bin/env bash
# Local downloads, identities, settings and generated files; no services/network.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
BASE_DIR="$TEMP/state"; LIB_DIR="$TEMP/lib"; SBM_TEST_MODE=1
source "$ROOT/lib/env.sh"
source "$ROOT/lib/io.sh"
source "$ROOT/lib/fmt.sh"
source "$ROOT/lib/storage.sh"
source "$ROOT/lib/settings.sh"
source "$ROOT/lib/node-auto.sh"
source "$ROOT/lib/otter.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected <$1>, got <$2>"; }
reject() { if "$@" >/dev/null 2>&1; then fail "accepted: $*"; fi; }
sum() { sha256sum "$1" | awk '{print $1}'; }
init_storage
(_verify_pins() {
  source "$ROOT/metadata/upstream.env"
  eq 0.2.7 "$OTTER_VERSION" pinned_version
  eq https://github.com/virgo699/otter-proxy/releases/download/v0.2.7 "$OTTER_RELEASE_BASE" pinned_upstream
  eq https://github.com/famintt/Singbox-Manager/releases/download/otter-static-0.2.7 "$OTTER_STATIC_BASE" pinned_static
  eq 712a48b5850cb649c266beba29062f896e2a11589ce635db81ebe65afee4e2dd "${OTTER_STATIC_SHA256[x86_64]}" static_x86
  eq 5e2450b01505574ba14b6ff5f64c3080c2118d1351cd14561a8eb35b64d152ef "${OTTER_STATIC_SHA256[aarch64]}" static_arm
  eq cde6e8c8ca49e40fe47c357482007398eb79231dd393e3ba814cc94821790617 "${OTTER_UPSTREAM_ARCHIVE_SHA256[x86_64]}" upstream_x86
  eq cb6b0c8bfa0e750e809e303631aa01a7957864e4235954802eaf23bf3bd9b9ed "${OTTER_UPSTREAM_ARCHIVE_SHA256[aarch64]}" upstream_arm
}; _verify_pins)

# Test mode itself never bypasses production identity checks.
(
  bin="$(otter_server_bin)"; mkdir -p "$(otter_bin_dir)"
  printf '#!/bin/sh\nprintf old\n' >"$bin"; chmod 0755 "$bin"; : >"${bin}.static"
  old="$(sum "$bin")"
  printf '#!/bin/sh\nexit 0\n' >"$TEMP/static"
  TEST_STATIC_SUM="$(sum "$TEMP/static")"
  otter_static_sha256() { printf '%s\n' "$TEST_STATIC_SUM"; }
  reject otter_binary_ready
  SBM_TEST_OTTER_BINARY_BYPASS=1 otter_binary_ready || fail fixture_bypass
  SBM_TEST_MODE=0 SBM_TEST_OTTER_BINARY_BYPASS=1 reject otter_binary_ready
  curl() { return 22; }
  reject otter_install_binary
  eq "$old" "$(sum "$bin")" failed_download_changed_binary
  curl() { local out='' prev='' arg; for arg in "$@"; do [ "$prev" != -o ] || out="$arg"; prev="$arg"; done; printf corrupt >"$out"; }
  reject otter_install_binary
  eq "$old" "$(sum "$bin")" digest_failure_changed_binary
  curl() { local out='' prev='' arg; for arg in "$@"; do [ "$prev" != -o ] || out="$arg"; prev="$arg"; done; cp "$TEMP/static" "$out"; }
  mv() { case "$*" in *'.candidate.'*) return 1 ;; *) command mv "$@" ;; esac; }
  reject otter_install_static_binary
  eq "$old" "$(sum "$bin")" rename_failure_changed_binary
  unset -f mv
  exec {OLD_BINARY_FD}<"$bin"
  otter_install_binary >/dev/null || fail static_install
  eq "$TEST_STATIC_SUM" "$(sum "$bin")" static_digest
  eq "$old" "$(sha256sum <&"$OLD_BINARY_FD" | awk '{print $1}')" atomic_open_reader
  exec {OLD_BINARY_FD}<&-
  otter_binary_ready || fail static_ready
  printf tamper >>"$bin"; reject otter_binary_ready
  otter_install_binary >/dev/null || fail tamper_repair
  ! compgen -G "${bin}.candidate.*" >/dev/null || fail static_candidate_leak
  # Verified upstream identity survives later starts without installer env vars.
  otter_install_static_binary() { return 1; }
  mkdir -p "$TEMP/archive/otter-proxy-linux-x86_64"
  printf '%s\n' '#!/bin/sh' 'echo otter-server 0.2.7' >"$TEMP/archive/otter-proxy-linux-x86_64/otter-server"
  tar -czf "$TEMP/upstream.tar.gz" -C "$TEMP/archive" otter-proxy-linux-x86_64
  TEST_ARCHIVE_SUM="$(sum "$TEMP/upstream.tar.gz")"
  curl() { local out='' prev='' arg; for arg in "$@"; do [ "$prev" != -o ] || out="$arg"; prev="$arg"; done; cp "$TEMP/upstream.tar.gz" "$out"; }
  printf stale >"$bin"; chmod 0755 "$bin"
  old="$(sum "$bin")"
  mv() { case "$*" in *'.verified.'*) return 1 ;; *) command mv "$@" ;; esac; }
  OTTER_UPSTREAM_SHA256="$TEST_ARCHIVE_SUM" reject otter_install_binary
  eq "$old" "$(sum "$bin")" receipt_failure_changed_binary
  unset -f mv
  mv() { case "$*" in *'.candidate.'*) return 1 ;; *) command mv "$@" ;; esac; }
  OTTER_UPSTREAM_SHA256="$TEST_ARCHIVE_SUM" reject otter_install_binary
  eq "$old" "$(sum "$bin")" upstream_rename_failure_changed_binary
  unset -f mv
  OTTER_ALLOW_UPSTREAM=1 OTTER_UPSTREAM_SHA256="$TEST_ARCHIVE_SUM" otter_install_binary >/dev/null || fail upstream_install
  receipt="${bin}.verified-$(sum "$bin")"
  [ -s "$receipt" ] && [ ! -e "${bin}.static" ] || fail upstream_record
  otter_binary_ready || fail upstream_later_ready
  OTTER_UPSTREAM_SHA256="$(printf '%064d' 0)" reject otter_binary_ready
  sed -i 's/^0\.2\.7 /0.2.6 /' "$receipt"; reject otter_binary_ready
  sed -i 's/^0\.2\.6 /0.2.7 /' "$receipt"
  printf tamper >>"$bin"; reject otter_binary_ready
  ! compgen -G "${bin}.candidate.*" >/dev/null || fail upstream_candidate_leak
)

effective_memory_kb() { printf '%s\n' "${TEST_MEMORY_KB:-524288}"; }
eq auto "$(settings_schema | jq -r .ot_quic_window.default)" profile_schema
TEST_MEMORY_KB=524287; eq default "$(otter_resolve_quic_window)" below_threshold
TEST_MEMORY_KB=524288; eq high "$(otter_resolve_quic_window)" at_threshold
TEST_MEMORY_KB=1048576; eq high "$(otter_resolve_quic_window)" large_memory
TEST_MEMORY_KB=0; eq default "$(otter_resolve_quic_window)" unknown_memory
TEST_MEMORY_KB=1048576
eq default "$(ot_quic_window=default otter_resolve_quic_window)" explicit_default
TEST_MEMORY_KB=131072
eq high "$(ot_quic_window=high otter_resolve_quic_window)" explicit_high
ot_quic_window=default settings_persist_environment
eq default "$(otter_resolve_quic_window)" saved_default
eq high "$(ot_quic_window=high otter_resolve_quic_window)" env_over_saved
ot_quic_window=auto settings_persist_environment
eq auto "$(get_setting ot_quic_window)" saved_auto
tuic_zero_rtt=0 settings_persist_environment
eq 0 "$(get_setting tuic_zero_rtt)" tuic_zero_rtt_persisted
reject settings_validate_value ot_quic_window invalid
before="$(sum "$SETTING_FILE")"
if ot_quic_window=invalid settings_persist_environment >/dev/null 2>&1; then fail invalid_profile_saved; fi
eq "$before" "$(sum "$SETTING_FILE")" invalid_profile_changed_settings
if ot_quic_window=invalid otter_resolve_quic_window >/dev/null 2>&1; then fail invalid_profile_resolved; fi

dir="$TEMP/generated"; mkdir -p "$dir"
for profile in default high; do
  otter_write_server_toml "$dir" 24444 token 1 "$profile" || fail write_toml
  if [ "$profile" = high ]; then stream=16777216; receive=67108864; send=33554432
  else stream=8388608; receive=33554432; send=16777216; fi
  grep -Fxq "quic_stream_receive_window_bytes = $stream" "$dir/server.toml" || fail stream_window
  grep -Fxq "quic_receive_window_bytes = $receive" "$dir/server.toml" || fail receive_window
  grep -Fxq "quic_send_window_bytes = $send" "$dir/server.toml" || fail send_window
done
otter_write_server_toml "$dir" 24444 token 0 default
grep -Fxq 'enable_quic = false' "$dir/server.toml" || fail tcp_only
before="$(sum "$dir/server.toml")"; reject otter_write_server_toml "$dir" 24444 token 1 invalid
eq "$before" "$(sum "$dir/server.toml")" invalid_profile_truncated_toml
token=$'quote" slash\\ newline\nend'
otter_write_server_toml "$dir" 24444 "$token" 1 default
TOKEN="$token" TOML_FILE="$dir/server.toml" python3 - <<'PY'
import os, tomllib
with open(os.environ['TOML_FILE'], 'rb') as source:
    assert tomllib.load(source)['token'] == os.environ['TOKEN']
PY

# JSON and fragment preserve the display name without changing TLS SNI.
printf '\060\003\002\001\000' >"$dir/server.crt"
reject otter_write_invitation "$dir" localhost:24444 www.apple.com token 1 $' \t\n'
otter_write_invitation "$dir" localhost:24444 www.apple.com token 1
jq -e 'has("name") | not' "$dir/invitation.json" >/dev/null || fail omitted_name
eq www.apple.com "$(otter_link_from_invitation "$dir" www.apple.com | cut -d '#' -f2)" name_fallback
display_name=$'HK "中文 #100%\n\t-Otter'
for quic in 0 1; do
  otter_write_invitation "$dir" '[2001:db8::1]:24444' www.apple.com token "$quic" "$display_name"
  eq "$display_name" "$(jq -r .name "$dir/invitation.json")" invitation_name
  eq www.apple.com "$(jq -r .server_name "$dir/invitation.json")" tls_name_unchanged
  eq '[2001:db8::1]:24444' "$(jq -r .server "$dir/invitation.json")" invitation_ipv6
  if [ "$quic" = 0 ]; then eq false "$(jq -r .enable_quic "$dir/invitation.json")" tcp_only_invitation
  else eq true "$(jq -r .enable_quic "$dir/invitation.json")" quic_invitation; fi
  link="$(otter_link_from_invitation "$dir" www.apple.com)"
  eq "$(url_encode "$display_name")" "${link#*#}" encoded_name
  payload="${link#otter://}"; payload="${payload%%#*}"
  case "$payload" in *[=+/]*) fail non_urlsafe_payload ;; esac
  while [ "$((${#payload} % 4))" -ne 0 ]; do payload+="="; done
  decoded="$(printf '%s' "$payload" | tr '_-' '/+' | base64 -d)"
  eq "$display_name" "$(jq -r .name <<<"$decoded")" payload_name
done

generate_tag() { printf 'generated-%s\n' "$1"; }
otter_generate_cert() { printf cert >"$1/server.crt"; printf key >"$1/server.key"; }
auto_save_node() { printf '%s\n' "$2" >"$TEMP/$1.node.json"; printf '%s\n' "$3" >"$TEMP/$1.secret.json"; }
ENV_NAME='香港 " #100%'; server_ip='2001:db8::1'; ot_quic_window=high
auto_add_otter 24444 >/dev/null || fail auto_add_otter
eq high "$(jq -r .otter_quic_window "$TEMP/generated-otter.node.json")" resolved_metadata
eq '[2001:db8::1]:24444' "$(jq -r .otter_advertise "$TEMP/generated-otter.node.json")" auto_ipv6
eq "$ENV_NAME-Otter" "$(jq -r .name "$(otter_node_file generated-otter invitation.json)")" auto_invitation_name
ENV_NAME='' auto_add_otter 24445 >/dev/null || fail unnamed_auto_add
jq -e 'has("name") | not' "$(otter_node_file generated-otter invitation.json)" >/dev/null || fail unnamed_invitation_name
auto_cert_bundle() { printf 'self|%s/cert.pem|%s/key.pem' "$TEMP" "$TEMP"; }
ENV_HY_SNI=example.com; auto_add_hy2 11443 >/dev/null || fail unaffected_hy2
eq hy2 "$(jq -r .protocol "$TEMP/generated-hy2.node.json")" unaffected_protocol
jq -e '(has("up_mbps") | not) and (has("down_mbps") | not)' "$TEMP/generated-hy2.node.json" >/dev/null || fail implicit_hy2_ceiling
up_mbps=008 down_mbps=800 auto_add_hy2 11444 >/dev/null || fail explicit_hy2_bandwidth
jq -e '.up_mbps == 8 and .down_mbps == 800' "$TEMP/generated-hy2.node.json" >/dev/null || fail normalized_hy2_bandwidth
jq -e 'has("otter_quic_window") | not' "$TEMP/generated-hy2.node.json" >/dev/null || fail leaked_profile
printf 'otter-config-regressions: verified updates, failure preservation, persisted profiles, window bounds, names, IPv6, TCP-only and unaffected HY2 passed\n'
