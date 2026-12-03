#!/usr/bin/env bash
# Already-uploaded local release acceptance; never connects to a remote host.
# bash tests/remote-candidate.sh --candidate-dir /upload/singbox-manager-vX.Y.Z \
#   --bundle /upload/singbox-manager-vX.Y.Z.tar.gz --checksums /upload/checksums.txt \
#   [--check | --apply] [--root-dir /]
# Default --check only copies state/certs into a private render/check sandbox.
# --apply uses the real project transaction; no packages/core installation,
# subscription writes, rep, or node/secret/certificate edits are requested.
# --root-dir maps installed paths below an existing disposable test root.
# stdout is one redacted JSON receipt; private diagnostics are deleted on exit.
# Failed rollback retains the real ready journal for normal project recovery.
# Rollback may renew temporary Argo endpoint_domain; all other identity remains
# strict and rollback_runtime_endpoint_changed explicitly reports that boundary.
# Do not run with bash -x or disclose the private work directory.
# Isolated render changes are intentionally confined to a subshell.
# shellcheck disable=SC2034,SC2030,SC2031
set -eEuo pipefail
umask 077

rc_hash() { sha256sum -- "$1" | awk '{print $1}'; }
rc_die() { exit "${1:-1}"; }
rc_path() {
  local path="$1" canonical
  case "$path" in /*) ;; *) return 1 ;; esac
  [[ "$path" != *[$'\n\r\t']* ]] || return 1
  [ -e "$path" ] || return 1
  canonical="$(realpath "$path")" || return 1
  [ "$canonical" = "$path" ] && [ ! -L "$path" ]
}
rc_manifest() (
  cd -- "$1" || exit 1
  local file
  while IFS= read -r -d '' file; do
    printf '%s\t%s\t%s\n' "$(rc_hash "$file")" "$(stat -c '%a:%u:%g' -- "$file")" "$file"
  done < <(find . -type f -print0 | sort -z)
)
rc_tree_hash() { rc_manifest "$1" | sha256sum | awk '{print $1}'; }
rc_identity() {
  jq -Sc 'with_entries(if .value.protocol == "vless-argo" and
    ((.value.argo_mode // "temp") == "temp") then .value |= del(.endpoint_domain) else . end)' "$1" |
    sha256sum | awk '{print $1}'
}
rc_paths() {
  local p="${RC_ROOT%/}"
  BASE_DIR="$p/usr/local/etc/singbox-manager"; LIB_DIR="$p/usr/local/lib/singbox-manager"
  INSTALL_BIN="$p/usr/local/bin/sbm"; MTP_BIN_PATH="$p/usr/local/bin/mtp"; MTP_BIN="$MTP_BIN_PATH"
  SINGBOX_BIN="$p/usr/local/bin/sing-box"; CLOUDFLARED_BIN="$p/usr/local/bin/cloudflared"
  UPSTREAM_ENV="$LIB_DIR/upstream.env"; WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"
  CONFIG_FILE="$BASE_DIR/config.json"; NODES_FILE="$BASE_DIR/nodes.json"
  SECRETS_FILE="$BASE_DIR/secrets.json"; SETTING_FILE="$BASE_DIR/settings.json"
  CERT_DIR="$BASE_DIR/certs"; LOG_DIR="$BASE_DIR/logs"; RUNTIME_DIR="$BASE_DIR/runtime"
  PID_FILE="$RUNTIME_DIR/sing-box.pid"; LOCK_FILE="$BASE_DIR/.lock"
  LOCK_DIR_FALLBACK="$LOCK_FILE.d"; LOCK_TIMEOUT=10; LOCK_HELD=false; LOCK_FD=""
  SERVICE_NAME=singbox-manager; WATCHDOG_SERVICE_NAME=singbox-manager-watchdog
  WATCHDOG_TIMER_NAME=singbox-manager-watchdog.timer
  SYSTEMD_SERVICE_FILE="$p/etc/systemd/system/$SERVICE_NAME.service"
  SYSTEMD_WATCHDOG_SERVICE_FILE="$p/etc/systemd/system/$WATCHDOG_SERVICE_NAME.service"
  SYSTEMD_WATCHDOG_TIMER_FILE="$p/etc/systemd/system/$WATCHDOG_TIMER_NAME"
  OPENRC_SERVICE_FILE="$p/etc/init.d/$SERVICE_NAME"
  DEFAULT_REALITY_SERVER=pypi.org; DEFAULT_TLS_SERVER=pypi.org
  REPO_OWNER=famintt; REPO_NAME=Singbox-Manager
}
rc_protected_now() {
  RC_NODES_NOW="$(rc_hash "$NODES_FILE")"; RC_IDENTITY_NOW="$(rc_identity "$NODES_FILE")"
  RC_SECRETS_NOW="$(rc_hash "$SECRETS_FILE")"; RC_CERTS_NOW="$(rc_tree_hash "$CERT_DIR")"
  RC_SETTINGS_NOW="$(rc_hash "$SETTING_FILE")"; RC_CORE_NOW="$(rc_hash "$SINGBOX_BIN")"
  if [ -f "$CLOUDFLARED_BIN" ]; then RC_CLOUD_NOW="$(rc_hash "$CLOUDFLARED_BIN")"; else RC_CLOUD_NOW=absent; fi
  RC_CONFIG_NOW="$(rc_hash "$CONFIG_FILE")"
}
rc_identity_unchanged() {
  [ "$RC_IDENTITY_NOW" = "$RC_IDENTITY_BEFORE" ] && [ "$RC_SECRETS_NOW" = "$RC_SECRETS_BEFORE" ] &&
    [ "$RC_CERTS_NOW" = "$RC_CERTS_BEFORE" ] && [ "$RC_SETTINGS_NOW" = "$RC_SETTINGS_BEFORE" ] &&
    [ "$RC_CORE_NOW" = "$RC_CORE_BEFORE" ] && [ "$RC_CLOUD_NOW" = "$RC_CLOUD_BEFORE" ]
}
rc_runtime_equal() {
  capture_service_runtime_state "$2" || return 1
  cmp -s "$1/service-active" "$2/service-active" && cmp -s "$1/argo-active-tags" "$2/argo-active-tags"
}
rc_receipt() {
  jq -cn --arg status "$RC_STATUS" --arg stage "$RC_STAGE" --arg mode "$RC_MODE" \
    --arg isolated_render_substage "$RC_RENDER_SUBSTAGE" \
    --arg candidate "$RC_VERSION" --arg installed "$RC_INSTALLED" --arg installed_after "$RC_INSTALLED_AFTER" --arg core "$RC_CORE_VERSION" \
    --arg bundle "$RC_BUNDLE_SHA" --arg checksums "$RC_CHECKSUMS_SHA" --arg core_before "$RC_CORE_BEFORE" --arg core_after "$RC_CORE_NOW" \
    --arg nodes "$RC_NODES_BEFORE" --arg secrets "$RC_SECRETS_BEFORE" --arg certs "$RC_CERTS_BEFORE" \
    --arg before "$RC_CONFIG_BEFORE" --arg after "$RC_CONFIG_NOW" --arg rendered "$RC_RENDERED_SHA" \
    --argjson nodes_count "$RC_NODE_COUNT" --argjson argo_count "$RC_ARGO_COUNT" \
    --argjson active_before "$RC_ACTIVE_BEFORE" --argjson active_after "$RC_ACTIVE_AFTER" \
    --argjson argo_before "$RC_ARGO_BEFORE" --argjson argo_after "$RC_ARGO_AFTER" \
    --argjson source "$RC_SOURCE_OK" --argjson render "$RC_RENDER_OK" --argjson exact "$RC_EXACT_OK" \
    --argjson identity "$RC_IDENTITY_OK" --argjson runtime "$RC_RUNTIME_OK" --argjson cleanup "$RC_CLEANUP_OK" \
    --argjson rollback "$RC_ROLLBACK" --argjson rollback_ok "$RC_ROLLBACK_OK" \
    --argjson renewed "$RC_ENDPOINT_CHANGED" --argjson pending "$RC_PENDING" --argjson applied "$RC_COMMITTED" --argjson code "$RC_EXIT" \
    '{status:$status,stage:$stage,isolated_render_substage:$isolated_render_substage,mode:$mode,applied:$applied,exit_code:$code,
      versions:{installed:$installed,installed_after:$installed_after,candidate:$candidate,core:$core},
      counts:{nodes:$nodes_count,argo_nodes:$argo_count,argo_active_before:$argo_before,argo_active_after:$argo_after},
      hashes:{bundle:$bundle,checksums:$checksums,core_before:$core_before,core_after:$core_after,nodes_before:$nodes,secrets_before:$secrets,certificates_before:$certs,
        config_before:$before,config_after:$after,isolated_config:$rendered},
      checks:{source_verified:$source,isolated_render_core_check:$render,exact_protected_state_unchanged:$exact,
        identity_integrity:$identity,runtime_state_restored:$runtime,cleanup_complete:$cleanup},
      service_active_before:$active_before,service_active_after:$active_after,
      rollback_attempted:$rollback,rollback_completed:$rollback_ok,
      rollback_runtime_endpoint_changed:$renewed,pending_transaction:$pending}' >&3
}
rc_finish() {
  local code="$1" txn="${BASE_DIR:-}/.script-update" observed
  [ "${RC_OWNER:-}" = "$BASHPID" ] || exit "$code"
  trap - EXIT ERR; trap '' INT TERM; set +e
  RC_EXIT="$code"
  if [ "$RC_TXN_STARTED" = true ] && [ -f "$txn/ready" ]; then
    RC_ROLLBACK=true
    if rollback_script_update "$txn" 3>&-; then RC_ROLLBACK_OK=true; else RC_EXIT=1; fi
  fi
  if [ "$RC_BASELINE" = true ]; then
    if rc_protected_now && rc_identity_unchanged; then RC_IDENTITY_OK=true; else RC_IDENTITY_OK=false; RC_EXIT=1; fi
    if [ "$RC_IDENTITY_OK" = true ] && [ "$RC_NODES_NOW" = "$RC_NODES_BEFORE" ]; then RC_EXACT_OK=true; else RC_EXACT_OK=false; fi
    if [ "$RC_ROLLBACK" = true ] && [ "$RC_IDENTITY_OK" = true ] && [ "$RC_NODES_NOW" != "$RC_NODES_BEFORE" ]; then RC_ENDPOINT_CHANGED=true; fi
    if [ "$RC_COMMITTED" = true ] && [ "$RC_EXACT_OK" != true ]; then RC_EXIT=1; fi
    RC_INSTALLED_AFTER="$(sed -n 's/^SCRIPT_VERSION="\([0-9.]*\)"$/\1/p' "$INSTALL_BIN" | head -n 1)"
    if [ "$RC_COMMITTED" = true ] && [ "$RC_INSTALLED_AFTER" != "${RC_VERSION#v}" ]; then RC_EXIT=1; fi
    if [ "$RC_MODE" = check ] && [ "$RC_CONFIG_NOW" != "$RC_CONFIG_BEFORE" ]; then RC_EXIT=1; RC_EXACT_OK=false; fi
    if [ "$RC_ROLLBACK_OK" = true ] && [ "$RC_CONFIG_NOW" != "$RC_CONFIG_BEFORE" ]; then RC_EXIT=1; fi
  fi
  if [ "$RC_RUNTIME_CAPTURED" = true ]; then
    observed="$RC_WORK/final-runtime"
    if rc_runtime_equal "$RC_WORK/original-runtime" "$observed"; then RC_RUNTIME_OK=true; else RC_RUNTIME_OK=false; RC_EXIT=1; fi
    RC_ACTIVE_AFTER=false; [ "$(cat "$observed/service-active" 2>/dev/null)" != 1 ] || RC_ACTIVE_AFTER=true
    RC_ARGO_AFTER="$(wc -l <"$observed/argo-active-tags" 2>/dev/null || printf 0)"; RC_ARGO_AFTER="${RC_ARGO_AFTER//[[:space:]]/}"
  fi
  if [ -f "$txn/ready" ] || [ -f "${BASE_DIR:-}/.auto-transaction/ready" ]; then RC_PENDING=true; fi
  if declare -F release_lock >/dev/null; then release_lock || RC_EXIT=1; fi
  # Only fixed enum values cross the subshell/receipt boundary, never raw logs.
  if [ -n "$RC_WORK" ] && [ -f "$RC_WORK/render-stage" ]; then
    IFS= read -r observed <"$RC_WORK/render-stage"
    case "$observed" in
    copy_state | certificate_remap | sandbox_setup | baseline_hashes | render_config | core_check | nodes_hash | secrets_hash | settings_hash | certificates_hash | complete)
      RC_RENDER_SUBSTAGE="$observed" ;;
    *) RC_RENDER_SUBSTAGE=unavailable ;;
    esac
  fi
  if [ -n "$RC_WORK" ] && [ "$RC_WORK" != / ]; then
    if rm -rf -- "$RC_WORK"; then RC_CLEANUP_OK=true; else RC_CLEANUP_OK=false; RC_EXIT=1; fi
  else RC_CLEANUP_OK=true; fi
  if [ "$RC_EXIT" -ne 0 ]; then RC_STATUS=failed; fi
  rc_receipt
  exit "$RC_EXIT"
}
rc_disk() {
  local target required="$1" available; shift
  for target in "$@"; do
    available="$(df -Pk -- "$target" | awk 'NR==2 {print $4}')"
    [[ "$available" =~ ^[0-9]+$ ]] && [ "$available" -ge "$required" ] || return 1
  done
}
rc_source() {
  local name expected top file bytes total
  name="${RC_BUNDLE##*/}"
  [[ "$name" =~ ^singbox-manager-v[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz$ ]] || return 1
  RC_VERSION="${name#singbox-manager-}"; RC_VERSION="${RC_VERSION%.tar.gz}"; top="singbox-manager-$RC_VERSION"
  bytes="$(stat -c %s -- "$RC_BUNDLE")"; [ "$bytes" -le 268435456 ] || return 1
  cp -- "$RC_BUNDLE" "$RC_WORK/bundle.tar.gz"; cp -- "$RC_CHECKSUMS" "$RC_WORK/checksums.txt"
  expected="$(awk -v name="$name" '$2==name {if(NF!=2 || length($1)!=64 || $1 ~ /[^0-9a-fA-F]/) bad=1; n++; h=tolower($1)} END {if(n!=1 || bad) exit 1; print h}' "$RC_WORK/checksums.txt")" || return 1
  RC_BUNDLE_SHA="$(rc_hash "$RC_WORK/bundle.tar.gz")"; RC_CHECKSUMS_SHA="$(rc_hash "$RC_WORK/checksums.txt")"
  [ "$expected" = "$RC_BUNDLE_SHA" ] || return 1
  tar -tzf "$RC_WORK/bundle.tar.gz" >"$RC_WORK/archive-paths"
  awk -v top="$top" 'length($0)>250 || $0 !~ /^[A-Za-z0-9._\/-]+$/ || $0 ~ /(^|\/)\.\.(\/|$)/ || ($0!=top && $0!=top "/" && index($0,top "/")!=1) {bad=1} END {exit bad || NR==0 || NR>10000}' "$RC_WORK/archive-paths" || return 1
  sed 's@/$@@' "$RC_WORK/archive-paths" | sort | uniq -d >"$RC_WORK/duplicates"; [ ! -s "$RC_WORK/duplicates" ] || return 1
  tar -tvzf "$RC_WORK/bundle.tar.gz" >"$RC_WORK/archive-types"
  total="$(awk 'substr($0,1,1)!="-" && substr($0,1,1)!="d" {bad=1} {size+=$3} END {if(bad || size>536870912) exit 1; printf "%.0f",size}' "$RC_WORK/archive-types")" || return 1
  rc_disk "$((total / 1024 + 65536))" "$RC_WORK" || return 1
  mkdir "$RC_WORK/extracted"; tar --no-same-owner -xzf "$RC_WORK/bundle.tar.gz" -C "$RC_WORK/extracted"
  RC_VERIFIED="$RC_WORK/extracted/$top"
  [ -d "$RC_VERIFIED" ] && [ -z "$(find "$RC_CANDIDATE" ! -type d ! -type f -print -quit)" ] || return 1
  # The upload's ownership is not a release property; bytes and modes must match.
  rc_manifest "$RC_VERIFIED" | sed -E 's/\t([0-7]+):[0-9]+:[0-9]+\t/\t\1\t/' >"$RC_WORK/bundle-manifest"
  rc_manifest "$RC_CANDIDATE" | sed -E 's/\t([0-7]+):[0-9]+:[0-9]+\t/\t\1\t/' >"$RC_WORK/candidate-manifest"
  cmp -s "$RC_WORK/bundle-manifest" "$RC_WORK/candidate-manifest" || return 1
  [ "$(tr -d '\r\n' <"$RC_VERIFIED/VERSION")" = "$RC_VERSION" ] || return 1
  grep -qx 'SINGBOX_VERSION="v1.14.0"' "$RC_VERIFIED/metadata/upstream.env" || return 1
  for file in "$RC_VERIFIED"/lib/*.sh "$RC_VERIFIED"/metadata/upstream.env; do bash -n "$file" || return 1; done
  RC_SOURCE_OK=true
}
rc_load() {
  SOURCE_ROOT="$RC_VERIFIED"
  # Execute only the immutable verified extraction, never an installed entry.
  # shellcheck source=/dev/null
  . "$SOURCE_ROOT/lib/env.sh"
  # shellcheck source=/dev/null
  . "$SOURCE_ROOT/metadata/upstream.env"
  sbm_load_all
  SCRIPT_VERSION="${RC_VERSION#v}"
}
rc_state() {
  local file tag path
  for file in "$BASE_DIR" "$LIB_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "${INSTALL_BIN%/*}"; do rc_path "$file" && [ -d "$file" ] || return 1; done
  for file in "$NODES_FILE" "$SECRETS_FILE" "$SETTING_FILE" "$CONFIG_FILE" "$SINGBOX_BIN" "$INSTALL_BIN" "$UPSTREAM_ENV"; do rc_path "$file" && [ -f "$file" ] || return 1; done
  [ -x "$SINGBOX_BIN" ] || return 1
  RC_CORE_VERSION="$("$SINGBOX_BIN" version | sed -n '1s/^sing-box version //p')"; [ "$RC_CORE_VERSION" = 1.14.0 ] || return 1
  RC_INSTALLED="$(sed -n 's/^SCRIPT_VERSION="\([0-9.]*\)"$/\1/p' "$INSTALL_BIN" | head -n 1)"
  [[ "$RC_INSTALLED" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  for file in "$NODES_FILE" "$SECRETS_FILE"; do jq -e 'type=="object" and all(.[];type=="object")' "$file" >/dev/null || return 1; done
  jq -e 'type=="object"' "$SETTING_FILE" >/dev/null || return 1
  jq -e 'type=="object"' "$CONFIG_FILE" >/dev/null || return 1
  [ -z "$(find "$CERT_DIR" ! -type d ! -type f -print -quit)" ] || return 1
  jq -r 'to_entries[] | .key as $tag | [(.value.certificate_path // ""),(.value.key_path // "")][] | select(.!="") | [$tag,.] | @tsv' "$NODES_FILE" >"$RC_WORK/certificate-paths"
  while IFS=$'\t' read -r tag path; do [[ "$tag" =~ ^[a-zA-Z0-9_-]+$ ]] && managed_cert_path "$tag" "$path" && rc_path "$path" && [ -r "$path" ] || return 1; done <"$RC_WORK/certificate-paths"
  if [ -e "$CLOUDFLARED_BIN" ]; then rc_path "$CLOUDFLARED_BIN" && [ -x "$CLOUDFLARED_BIN" ] || return 1; fi
  RC_NODE_COUNT="$(jq length "$NODES_FILE")"; RC_ARGO_COUNT="$(jq '[.[]|select(.protocol=="vless-argo")]|length' "$NODES_FILE")"
  rc_protected_now
  RC_NODES_BEFORE="$RC_NODES_NOW"; RC_IDENTITY_BEFORE="$RC_IDENTITY_NOW"; RC_SECRETS_BEFORE="$RC_SECRETS_NOW"
  RC_CERTS_BEFORE="$RC_CERTS_NOW"; RC_SETTINGS_BEFORE="$RC_SETTINGS_NOW"; RC_CORE_BEFORE="$RC_CORE_NOW"
  RC_CLOUD_BEFORE="$RC_CLOUD_NOW"; RC_CONFIG_BEFORE="$RC_CONFIG_NOW"; RC_BASELINE=true
  rc_disk "$(( $(du -sk "$BASE_DIR" "$LIB_DIR" "$SINGBOX_BIN" | awk '{n+=$1}END{print n}') * 2 + 65536 ))" "$BASE_DIR" "$LIB_DIR" "${INSTALL_BIN%/*}" "$RC_WORK" || return 1
  validate_project_generation "$RC_VERIFIED" "$RC_VERSION"
}
rc_preserved_clash_port() {
  local saved controller
  saved="$(jq -er '.clash_api_port | select(type=="string" or type=="number") | tostring' "$SETTING_FILE")" || return 1
  [[ "$saved" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$saved" -le 65535 ] || return 1
  controller="$(jq -er '.experimental.clash_api.external_controller | select(type=="string")' "$CONFIG_FILE")" || return 1
  case "$controller" in
    "127.0.0.1:$saved" | "[::1]:$saved") printf '%s' "$saved" ;;
    *) return 1 ;;
  esac
}
rc_render_mark() { printf '%s\n' "$1" >"$RC_WORK/render-stage"; }
rc_render_check() (
  local original_cert="$CERT_DIR" stage="$RC_WORK/state" expected_nodes expected_certs
  rc_render_mark copy_state
  mkdir -m 700 "$stage"
  cp -- "$NODES_FILE" "$stage/nodes.json"; cp -- "$SECRETS_FILE" "$stage/secrets.json"
  cp -- "$SETTING_FILE" "$stage/settings.json"; cp -- "$CONFIG_FILE" "$stage/config.json"; cp -a -- "$CERT_DIR" "$stage/certs"
  rc_render_mark certificate_remap
  jq --arg old "$original_cert/" --arg new "$stage/certs/" 'with_entries(.value |=
    (if (.certificate_path // "")!="" then .certificate_path = ($new + (.certificate_path|ltrimstr($old))) else . end |
     if (.key_path // "")!="" then .key_path = ($new + (.key_path|ltrimstr($old))) else . end))' "$stage/nodes.json" >"$stage/remapped.json"
  mv -- "$stage/remapped.json" "$stage/nodes.json"
  rc_render_mark sandbox_setup
  BASE_DIR="$stage"; LIB_DIR="$RC_WORK/stage-lib"; CERT_DIR="$stage/certs"; LOG_DIR="$stage/logs"; RUNTIME_DIR="$stage/runtime"
  NODES_FILE="$stage/nodes.json"; SECRETS_FILE="$stage/secrets.json"; SETTING_FILE="$stage/settings.json"; CONFIG_FILE="$stage/config.json"
  PID_FILE="$RUNTIME_DIR/sing-box.pid"; LOCK_FILE="$stage/.lock"; LOCK_DIR_FALLBACK="$LOCK_FILE.d"
  mkdir -m 700 "$LIB_DIR" "$LOG_DIR" "$RUNTIME_DIR"
  rc_render_mark baseline_hashes
  expected_nodes="$(rc_hash "$NODES_FILE")"; expected_certs="$(rc_tree_hash "$CERT_DIR")"
  # Keep this function a standalone command: conditional invocation disables errexit.
  rc_render_mark render_config
  render_config
  rc_render_mark core_check
  "$SINGBOX_BIN" check -c "$CONFIG_FILE"
  rc_render_mark nodes_hash
  [ "$(rc_hash "$NODES_FILE")" = "$expected_nodes" ]
  rc_render_mark secrets_hash
  [ "$(rc_hash "$SECRETS_FILE")" = "$RC_SECRETS_BEFORE" ]
  rc_render_mark settings_hash
  [ "$(rc_hash "$SETTING_FILE")" = "$RC_SETTINGS_BEFORE" ]
  rc_render_mark certificates_hash
  [ "$(rc_tree_hash "$CERT_DIR")" = "$expected_certs" ]
  rc_render_mark complete
)
rc_installed_equal() {
  local file
  for file in "$RC_VERIFIED"/lib/*.sh; do cmp -s "$file" "$LIB_DIR/${file##*/}" || return 1; done
  cmp -s "$RC_VERIFIED/sb.sh" "$INSTALL_BIN" && cmp -s "$RC_VERIFIED/mtp.sh" "$MTP_BIN_PATH" &&
    cmp -s "$RC_VERIFIED/scripts/watchdog.sh" "$WATCHDOG_TARGET" && cmp -s "$RC_VERIFIED/metadata/upstream.env" "$UPSTREAM_ENV"
}
rc_main() {
  local clash_api_port=""
  exec 3>&1
  RC_OWNER="$BASHPID"; RC_MODE=check; RC_STAGE=arguments; RC_STATUS=failed; RC_ROOT=/
  RC_WORK=""; RC_CANDIDATE=""; RC_BUNDLE=""; RC_CHECKSUMS=""; RC_VERSION=""; RC_INSTALLED=""; RC_CORE_VERSION=""
  RC_BUNDLE_SHA=""; RC_CHECKSUMS_SHA=""; RC_RENDERED_SHA=""; RC_CONFIG_BEFORE=""; RC_CONFIG_NOW=""
  RC_NODES_BEFORE=""; RC_IDENTITY_BEFORE=""; RC_SECRETS_BEFORE=""; RC_CERTS_BEFORE=""
  RC_NODE_COUNT=0; RC_ARGO_COUNT=0; RC_ARGO_BEFORE=0; RC_ARGO_AFTER=0; RC_ACTIVE_BEFORE=null; RC_ACTIVE_AFTER=null
  RC_SOURCE_OK=false; RC_RENDER_OK=false; RC_RENDER_SUBSTAGE=not_started; RC_EXACT_OK=false; RC_IDENTITY_OK=false; RC_RUNTIME_OK=false
  RC_BASELINE=false; RC_RUNTIME_CAPTURED=false; RC_TXN_STARTED=false; RC_ROLLBACK=false; RC_ROLLBACK_OK=false
  RC_ENDPOINT_CHANGED=false; RC_PENDING=false; RC_CLEANUP_OK=false; RC_EXIT=1
  RC_COMMITTED=false; RC_INSTALLED_AFTER=""; RC_CORE_BEFORE=""; RC_CORE_NOW=""
  trap 'rc_finish "$?"' EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM
  command -v jq >/dev/null || { printf '{"status":"failed","stage":"missing_jq","exit_code":2}\n' >&3; trap - EXIT; exit 2; }
  RC_WORK="$(mktemp -d /tmp/sbm-remote-candidate.XXXXXXXX)"
  exec >"$RC_WORK/diagnostics.log" 2>&1
  local arg seen_mode=false
  declare -A seen=()
  while [ "$#" -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
    --check | --apply) [ "$seen_mode" = false ] || rc_die 2; seen_mode=true; RC_MODE="${arg#--}" ;;
    --candidate-dir | --bundle | --checksums | --root-dir)
      if [ "$#" -eq 0 ] || [ -n "${seen[$arg]:-}" ]; then rc_die 2; fi
      seen[$arg]=1
      case "$arg" in --candidate-dir) RC_CANDIDATE="$1" ;; --bundle) RC_BUNDLE="$1" ;; --checksums) RC_CHECKSUMS="$1" ;; --root-dir) RC_ROOT="$1" ;; esac
      shift ;;
    *) rc_die 2 ;;
    esac
  done
  if [ "$EUID" -ne 0 ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then rc_die 2; fi
  for arg in awk bash cat chmod cmp cp df du find grep head install mktemp mv realpath rm sed sha256sum sort stat tar tr uniq wc; do command -v "$arg" >/dev/null || rc_die 2; done
  if ! { rc_path "$RC_CANDIDATE" && [ -d "$RC_CANDIDATE" ] && rc_path "$RC_BUNDLE" && [ -f "$RC_BUNDLE" ] &&
    rc_path "$RC_CHECKSUMS" && [ -f "$RC_CHECKSUMS" ] && rc_path "$RC_ROOT" && [ -d "$RC_ROOT" ]; }; then rc_die 2; fi
  RC_STAGE=source_verification
  rc_source
  rc_paths
  RC_STAGE=pending_transaction
  if [ -e "$BASE_DIR/.script-update/ready" ] || [ -e "$BASE_DIR/.auto-transaction/ready" ]; then rc_die; fi
  RC_STAGE=state_preflight
  rc_load
  rc_state
  # A copied config still sees host listeners; retain only its verified saved port.
  if clash_api_enabled; then clash_api_port="$(rc_preserved_clash_port)"; fi
  RC_STAGE=isolated_render
  rc_render_check
  RC_RENDERED_SHA="$(rc_hash "$RC_WORK/state/config.json")"; RC_RENDER_OK=true
  rc_protected_now; rc_identity_unchanged; [ "$RC_NODES_NOW" = "$RC_NODES_BEFORE" ] && [ "$RC_CONFIG_NOW" = "$RC_CONFIG_BEFORE" ]
  if [ "$RC_MODE" = check ]; then RC_STAGE=checked; RC_STATUS=passed; return 0; fi
  RC_STAGE=lock
  command -v flock >/dev/null || rc_die
  acquire_lock
  if [ -e "$BASE_DIR/.script-update/ready" ] || [ -e "$BASE_DIR/.auto-transaction/ready" ]; then rc_die; fi
  rc_protected_now; rc_identity_unchanged; [ "$RC_NODES_NOW" = "$RC_NODES_BEFORE" ] && [ "$RC_CONFIG_NOW" = "$RC_CONFIG_BEFORE" ]
  RC_STAGE=runtime_capture
  capture_service_runtime_state "$RC_WORK/original-runtime"; RC_RUNTIME_CAPTURED=true
  RC_ACTIVE_BEFORE=false; [ "$(cat "$RC_WORK/original-runtime/service-active")" != 1 ] || RC_ACTIVE_BEFORE=true
  RC_ARGO_BEFORE="$(wc -l <"$RC_WORK/original-runtime/argo-active-tags")"; RC_ARGO_BEFORE="${RC_ARGO_BEFORE//[[:space:]]/}"
  if [ "$RC_ARGO_BEFORE" -gt 0 ]; then [ -x "$CLOUDFLARED_BIN" ] || rc_die; fi
  RC_STAGE=transaction_snapshot; RC_TXN_STARTED=true
  begin_script_update_transaction
  RC_STAGE=install_generation
  install_project_generation "$RC_VERIFIED"
  RC_STAGE=production_render
  render_config
  "$SINGBOX_BIN" check -c "$CONFIG_FILE"
  RC_STAGE=runtime_restore
  restore_service_runtime_state "$_INSTALL_ROLLBACK_DIR" 3>&-
  rc_runtime_equal "$RC_WORK/original-runtime" "$RC_WORK/verified-runtime"
  RC_STAGE=integrity_check
  rc_protected_now; rc_identity_unchanged; [ "$RC_NODES_NOW" = "$RC_NODES_BEFORE" ]
  rc_installed_equal
  RC_STAGE=commit
  commit_script_update_transaction
  RC_TXN_STARTED=false; RC_COMMITTED=true; RC_STAGE=committed; RC_STATUS=passed
}

# Executing always enters a clean environment so exported node/settings/path
# overrides cannot alter the reviewed operation. Sourcing only defines helpers.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  # shellcheck disable=SC2016
  exec env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C HOME=/root \
    bash -c 'source "$1"; shift; rc_main "$@"' remote-candidate "$(realpath "$0")" "$@"
fi
