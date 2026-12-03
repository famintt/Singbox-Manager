#!/usr/bin/env bash
# Real local data paths through the already verified sing-box 1.14.0 core.
# Usage: SINGBOX_BIN=/verified/sing-box bash tests/protocol-live.sh
# Optional: PROTOCOL_LIVE_KEEP=1 retains synthetic fixtures, configs and logs.
# PROTOCOL_LIVE_REPORT_DIR writes safe summary/matrix/metadata/source hashes.
# The report directory must be new; no config, secrets, URI or log is archived.
# No downloads, installed state, public endpoints or third-party URI importers.
set -eEuo pipefail
umask 077
SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${SINGBOX_BIN:-}" ] || [ ! -x "$SINGBOX_BIN" ]; then
  printf 'SINGBOX_BIN must name an already verified executable 1.14.0 core.\n' >&2
  exit 2
fi
SINGBOX_BIN="$(cd -- "$(dirname -- "$SINGBOX_BIN")" && pwd)/$(basename -- "$SINGBOX_BIN")"
for tool in jq openssl python3 sha256sum; do
  command -v "$tool" >/dev/null || { printf 'Missing test dependency: %s\n' "$tool" >&2; exit 2; }
done
_version="$("$SINGBOX_BIN" version | sed -n '1s/^sing-box version //p')"
[ "$_version" = 1.14.0 ] || { printf 'Expected exactly sing-box 1.14.0, got: %s\n' "$_version" >&2; exit 2; }
_work="${PROTOCOL_LIVE_WORKDIR:-$HOME/work}"
mkdir -p -- "$_work"
_work="$(cd -- "$_work" && pwd -P)"
case "$_work/" in /mnt/*) printf 'Use a native Linux work directory, not /mnt.\n' >&2; exit 2 ;; esac
TEST_ROOT="$(mktemp -d "$_work/sbm-protocol-live.XXXXXX")"
cleanup() {
  local rc=$?
  if [ "${PROTOCOL_LIVE_KEEP:-0}" = 1 ] || [ "$rc" -ne 0 ]; then
    printf 'EVIDENCE: %s\n' "$TEST_ROOT"
  else
    rm -rf -- "$TEST_ROOT"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$TEST_ROOT/source/lib" "$TEST_ROOT/source/tests" "$TEST_ROOT/exports"
# Copy only source modules and these tests. Hash both ends and reject a torn
# sample if another agent edits any input while this snapshot is being copied.
_snapshot_hashes() {
  (cd -- "$SOURCE_ROOT" && sha256sum lib/*.sh tests/protocol-live.sh tests/protocol-live-helper.py)
}
_snapshot_hashes >"$TEST_ROOT/source.sha256"
cp -- "$SOURCE_ROOT"/lib/*.sh "$TEST_ROOT/source/lib/"
cp -- "$SOURCE_ROOT/tests/protocol-live.sh" "$SOURCE_ROOT/tests/protocol-live-helper.py" "$TEST_ROOT/source/tests/"
_snapshot_hashes >"$TEST_ROOT/source-after.sha256"
cmp -s "$TEST_ROOT/source.sha256" "$TEST_ROOT/source-after.sha256" || {
  printf 'Source changed during sampling; rerun after the candidate is stable.\n' >&2; exit 2;
}
(cd -- "$TEST_ROOT/source" && sha256sum -c "$TEST_ROOT/source.sha256" >/dev/null)
{
  date -u '+sampled_at=%Y-%m-%dT%H:%M:%SZ'
  printf 'source_root=%s\n' "$SOURCE_ROOT"
  printf 'sample_label=%s\n' "${PROTOCOL_LIVE_SAMPLE:-unspecified-local-snapshot}"
  printf 'source_manifest_sha256='
  sha256sum "$TEST_ROOT/source.sha256" | cut -d ' ' -f 1
  printf 'core_sha256='
  sha256sum "$SINGBOX_BIN" | cut -d ' ' -f 1
  "$SINGBOX_BIN" version
  if command -v git >/dev/null && git -C "$SOURCE_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$SOURCE_ROOT" rev-parse HEAD
    git -C "$SOURCE_ROOT" status --short -- lib tests/protocol-live.sh tests/protocol-live-helper.py
  fi
} >"$TEST_ROOT/sampling.txt"
cat "$TEST_ROOT/sampling.txt"
SOURCE_ROOT="$TEST_ROOT/source"
export SOURCE_ROOT SINGBOX_BIN BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/source/lib"
export CERT_DIR="$TEST_ROOT/state/certs" LOG_DIR="$TEST_ROOT/state/logs" RUNTIME_DIR="$TEST_ROOT/state/runtime"
export NODES_FILE="$TEST_ROOT/state/nodes.json" SECRETS_FILE="$TEST_ROOT/state/secrets.json"
export CONFIG_FILE="$TEST_ROOT/state/config.json" SETTING_FILE="$TEST_ROOT/state/settings.json" LOCK_FILE="$TEST_ROOT/state/.lock"
export CLOUDFLARED_BIN="$TEST_ROOT/no-cloudflared"
# shellcheck source=/dev/null
. "$SOURCE_ROOT/lib/env.sh"
sbm_load_all
while IFS= read -r _key; do unset -v "$_key"; done < <(settings_persisted_keys)
export dns_servers=off clash_api=off direct_host=127.0.0.1 server_ip=127.0.0.1 log_level=debug
init_storage
_generate_self_signed "$CERT_DIR/fixture.key" "$CERT_DIR/fixture.crt" node.example
_generate_self_signed "$CERT_DIR/other.key" "$CERT_DIR/other.crt" node.example
python3 "$SOURCE_ROOT/tests/protocol-live-helper.py" prepare "$TEST_ROOT" "$SINGBOX_BIN"
render_config
for _tag in anytls tuic hy2 ws snell5 snell6 socks; do
  build_share_link "$_tag" 127.0.0.1 >"$TEST_ROOT/exports/$_tag.txt"
done
python3 "$SOURCE_ROOT/tests/protocol-live-helper.py" run "$TEST_ROOT" "$SINGBOX_BIN"
