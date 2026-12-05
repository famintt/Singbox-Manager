#!/usr/bin/env bash
# Focused deletion transactions: real temporary state/certificates, no host services or network.
# shellcheck disable=SC2034,SC2317
set -eEuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "${1:-}" != --case ]; then
  pass=0 fail=0
  cases=()
  for action in all single; do
    for point in init lock backup begin cert-read key-read stop cert-rm nodes-write secrets-write render reload sanitize commit success inactive-reload rollback-retry int term; do
      cases+=("$action-$point")
    done
  done
  cases+=(all-tags all-wipe-mktemp all-wipe-printf all-wipe-chmod single-protocol single-cancel single-invalid-selection)
  for name in "${cases[@]}"; do
    if bash "$0" --case "$name"; then pass=$((pass+1)); printf 'PASS %s\n' "$name"; else fail=$((fail+1)); printf 'FAIL %s\n' "$name" >&2; fi
  done
  printf 'delete-transactions: %s passed, %s failed\n' "$pass" "$fail"
  [ "$fail" -eq 0 ]
  exit $?
fi
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
export BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib" SBM_TEST_MODE=1
# shellcheck source=../lib/env.sh
source "$ROOT_DIR/lib/env.sh"
for module in io storage settings network cert argo otter resources service sub node-auto node-cmd; do
  # shellcheck source=/dev/null
  source "$ROOT_DIR/lib/$module.sh"
done
init_storage
mode="$2" action="${2%%-*}" fault="${2#*-}"
EVENTS="$TEST_ROOT/events" MESSAGES="$TEST_ROOT/messages"
: >"$EVENTS"
: >"$MESSAGES"
fail() { printf 'assertion: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "expected [$1], got [$2]"; }
fail_once() {
  [ "$fault" = "$1" ] && [ ! -e "$TEST_ROOT/injected" ] || return 1
  : >"$TEST_ROOT/injected"
}
printf() {
  if [ "$1" = '{}\n' ] && fail_once wipe-printf; then return 61; fi
  builtin printf "$@"
}
state_digest() {
  (
    cd "$BASE_DIR"
    sha256sum nodes.json secrets.json config.json settings.json
    find certs -type f -exec sha256sum {} \; | LC_ALL=C sort
  )
}
assert_restored() {
  eq "$before" "$(state_digest)"
  [ -f "$TEST_ROOT/on-active" ] || fail 'original active tunnel was not restored'
  [ ! -e "$TEST_ROOT/off-active" ] || fail 'original stopped tunnel was started'
  if [ "$original_active" = 1 ]; then [ -f "$TEST_ROOT/main-active" ] || fail 'original active main was not restored'; else [ ! -e "$TEST_ROOT/main-active" ] || fail 'original stopped main was started'; fi
  [ ! -e "$BASE_DIR/.auto-transaction" ] || fail 'successful rollback retained transaction'
  if grep -q '^已删除' "$MESSAGES"; then fail 'failed deletion printed success'; fi
  [ "$LOCK_HELD" = false ] || fail 'deletion leaked its lock'
}
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost -keyout "$CERT_DIR/on.key" -out "$CERT_DIR/on.crt" >/dev/null 2>&1
cp "$CERT_DIR/on.key" "$CERT_DIR/off.key"
cp "$CERT_DIR/on.crt" "$CERT_DIR/off.crt"
printf retained >"$CERT_DIR/extra.keep"
jq -n --arg cert "$CERT_DIR" '{on:{protocol:"vless-argo",port:1080,certificate_path:($cert+"/on.crt"),key_path:($cert+"/on.key")},off:{protocol:"vless-argo",port:1081,certificate_path:($cert+"/off.crt"),key_path:($cert+"/off.key")}}' >"$NODES_FILE"
printf '{"on":{"test":"first"},"off":{"test":"second"}}\n' >"$SECRETS_FILE"
printf '{"inbounds":[{"tag":"original"}]}\n' >"$CONFIG_FILE"
printf '{"saved":"original"}\n' >"$SETTING_FILE"
touch "$TEST_ROOT/main-active" "$TEST_ROOT/on-active"
original_active=1
if [ "$fault" = inactive-reload ]; then rm "$TEST_ROOT/main-active"; original_active=0; fi
before="$(state_digest)"
print_ok() { printf '%s\n' "$*" >>"$MESSAGES"; }
select_node_tag() { [ "$fault" != invalid-selection ] || return 61; printf on; }
confirm_yes() { [ "$fault" != cancel ]; }
service_is_running() { [ -f "$TEST_ROOT/main-active" ]; }
argo_node_is_running() { [ -f "$TEST_ROOT/$1-active" ]; }
stop_service() { printf 'stop-main\n' >>"$EVENTS"; rm -f "$TEST_ROOT/main-active"; }
start_service() {
  printf 'start-main\n' >>"$EVENTS"
  if [ "$fault" = rollback-retry ] && [ ! -e "$TEST_ROOT/retry-allowed" ]; then return 62; fi
  touch "$TEST_ROOT/main-active"
}
stop_argo_node() {
  printf 'stop-%s\n' "$1" >>"$EVENTS"
  if fail_once stop; then return 61; fi
  rm -f "$TEST_ROOT/$1-active"
}
start_argo_node() { printf 'start-%s\n' "$1" >>"$EVENTS"; touch "$TEST_ROOT/$1-active"; }
node_value() {
  if { [ "$2" = certificate_path ] && fail_once cert-read; } || { [ "$2" = key_path ] && fail_once key-read; } || { [ "$2" = protocol ] && fail_once protocol; }; then return 61; fi
  record_value "$NODES_FILE" "$1" "$2"
}
render_config() {
  printf 'render\n' >>"$EVENTS"
  printf '{"rendered":true}\n' >"$CONFIG_FILE"
  case "$fault" in int) kill -INT "$BASHPID" ;; term) kill -TERM "$BASHPID" ;; esac
  [ "$fault" != render ]
}
reload_service() {
  printf 'reload\n' >>"$EVENTS"
  rm -f "$TEST_ROOT/main-active"
  case "$fault" in reload|inactive-reload|rollback-retry) return 61 ;; esac
  touch "$TEST_ROOT/main-active"
}
# Preserve the actual permission function except for one injected final-stage error.
eval "$(declare -f sanitize_permissions | sed '1s/sanitize_permissions /real_sanitize_permissions /')"
sanitize_permissions() { if fail_once sanitize; then return 61; fi; real_sanitize_permissions; }
mv() {
  local dest="${!#}"
  if { [ "$dest" = "$NODES_FILE" ] && fail_once nodes-write; } || { [ "$dest" = "$SECRETS_FILE" ] && fail_once secrets-write; }; then return 61; fi
  command mv "$@"
}
rm() {
  if [ "${!#}" = "$CERT_DIR/on.crt" ] && fail_once cert-rm; then return 61; fi
  command rm "$@"
}
mktemp() {
  if [[ "$*" == *'/.records.'* ]] && fail_once wipe-mktemp; then return 61; fi
  command mktemp "$@"
}
chmod() {
  if [[ "$*" == *'/.records.'* ]] && fail_once wipe-chmod; then return 61; fi
  command chmod "$@"
}
case "$fault" in
  init) init_storage() { return 61; } ;;
  lock) acquire_lock() { return 61; } ;;
  backup) backup_state() { return 61; } ;;
  begin) capture_service_runtime_state() { return 61; } ;;
  tags) iter_node_tags() { return 61; } ;;
  commit) commit_auto_install_transaction() { return 61; } ;;
esac
run_delete() { if [ "$action" = all ]; then delete_all_nodes; else delete_node; fi; }
case "$fault" in
  cancel|invalid-selection)
    if ! run_delete; then fail 'cancellation changed prior success status'; fi
    assert_restored
    eq 0 "$(find "$BASE_DIR" -path '*/backups/*' -type d | wc -l | tr -d ' ')"
    ;;
  success)
    if ! run_delete; then fail 'successful deletion failed'; fi
    if [ "$action" = all ]; then
      jq -e 'length == 0' "$NODES_FILE" >/dev/null
      jq -e 'length == 0' "$SECRETS_FILE" >/dev/null
      [ ! -e "$CERT_DIR/off.crt" ] && [ ! -e "$CERT_DIR/off.key" ] || fail 'all deletion retained off certificate'
    else
      jq -e '(has("on") | not) and has("off")' "$NODES_FILE" >/dev/null
      jq -e '(has("on") | not) and has("off")' "$SECRETS_FILE" >/dev/null
      [ -e "$CERT_DIR/off.crt" ] && [ -e "$CERT_DIR/off.key" ] || fail 'single deletion removed another certificate'
    fi
    [ ! -e "$CERT_DIR/on.crt" ] && [ ! -e "$CERT_DIR/on.key" ] || fail 'deleted node retained certificate'
    [ ! -e "$TEST_ROOT/on-active" ] && [ ! -e "$TEST_ROOT/off-active" ] || fail 'deleted or stopped tunnel remained active'
    [ -e "$CERT_DIR/extra.keep" ] || fail 'unrelated certificate file removed'
    [ ! -e "$BASE_DIR/.auto-transaction" ] || fail 'committed deletion retained journal'
    [ "$LOCK_HELD" = false ] || fail 'committed deletion leaked lock'
    grep -q '^已删除' "$MESSAGES"
    ;;
  int|term)
    set +e
    (setup_common_traps; if run_delete; then exit 98; else exit 99; fi)
    rc=$?
    set -e
    if [ "$fault" = int ]; then eq 130 "$rc"; else eq 143 "$rc"; fi
    assert_restored
    ;;
  rollback-retry)
    if run_delete; then fail 'deletion swallowed reload and rollback failures'; fi
    [ -f "$BASE_DIR/.auto-transaction/ready" ] || fail 'failed rollback discarded journal'
    if grep -q '^已删除' "$MESSAGES"; then fail 'failed deletion printed success'; fi
    : >"$TEST_ROOT/retry-allowed"
    recover_pending_transactions
    assert_restored
    ;;
  *)
    # Calling in if deliberately disables errexit throughout nested shell functions.
    if run_delete; then fail 'injected failure was reported as successful deletion'; fi
    assert_restored
    ;;
esac
