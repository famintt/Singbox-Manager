#!/usr/bin/env bash
# Targeted fault-path regression. No host services, network, credentials or full smoke.
# shellcheck disable=SC2034,SC2317
set -eEuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "${1:-}" != --case ]; then
  pass=0 fail=0
  for name in snapshot-node-scalar snapshot-secret-scalar snapshot-multidoc snapshot-reader-failure fallback-ownerless-reap fallback-kill-root fallback-kill-chooser fallback-kill-ticket fallback-concurrent watchdog-recovery watchdog-recovery-failure bootstrap-recovery-failure auto-alias-worker auto-alias-substore auto-alias-explicit snapshot-roundtrip snapshot-corruption snapshot-cert-mismatch snapshot-copy-failure fallback-live fallback-dead inherited-lock pid-lifecycle runtime-active-set bootstrap-valid bootstrap-corrupt auto-zero auto-interrupted auto-retry auto-term trap-exit trap-err trap-int trap-term trap-child service-start-failure service-nohup-dead service-readiness service-check whitelist-disabled whitelist-missing whitelist-ipv6-missing whitelist-empty whitelist-invalid whitelist-rule-failure whitelist-families; do
    if bash "$0" --case "$name"; then pass=$((pass + 1)); printf 'PASS %s\n' "$name"; else fail=$((fail + 1)); printf 'FAIL %s\n' "$name" >&2; fi
  done
  printf 'runtime-transactions: %s passed, %s failed\n' "$pass" "$fail"
  [ "$fail" -eq 0 ]
  exit $?
fi
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
export BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib" SBM_TEST_MODE=1
# shellcheck source=../lib/env.sh
source "$ROOT_DIR/lib/env.sh"
for module in io storage settings network argo resources service sub node-spec node-auto node-cmd; do
  # shellcheck source=/dev/null
  source "$ROOT_DIR/lib/$module.sh"
done
PID_FILE="$RUNTIME_DIR/sing-box.pid"
WATCHDOG_TIMER_NAME=sbm-test.timer
init_storage
EVENTS="$TEST_ROOT/events"
: >"$EVENTS"
fail() { printf 'assertion: %s\n' "$*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "expected [$1], got [$2]"; }
reject() { if "$@"; then fail "unexpected success: $*"; fi; }
node_fixture() {
  printf '{"on":{"protocol":"vless-argo","port":1080},"off":{"protocol":"vless-argo","port":1081}}\n' >"$NODES_FILE"
  printf '{"on":{},"off":{}}\n' >"$SECRETS_FILE"
}
runtime_mock() {
  service_is_running() { [ -f "$TEST_ROOT/main-active" ]; }
  argo_node_is_running() { [ -f "$TEST_ROOT/$1-active" ]; }
  stop_service() { printf 'stop-main\n' >>"$EVENTS"; rm -f "$TEST_ROOT/main-active"; }
  start_service() { printf 'start-main\n' >>"$EVENTS"; touch "$TEST_ROOT/main-active"; }
  stop_argo_node() { printf 'stop-%s\n' "$1" >>"$EVENTS"; rm -f "$TEST_ROOT/$1-active"; }
  start_argo_node() { printf 'start-%s\n' "$1" >>"$EVENTS"; touch "$TEST_ROOT/$1-active"; }
}
cert_fixture() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost -keyout "$CERT_DIR/node.key" -out "$CERT_DIR/node.crt" >/dev/null 2>&1
  jq -n --arg cert "$CERT_DIR/node.crt" --arg key "$CERT_DIR/node.key" '{node:{protocol:"anytls",certificate_path:$cert,key_path:$key}}' >"$NODES_FILE"
  printf '{"node":{}}\n' >"$SECRETS_FILE"
}
case "$2" in
snapshot-roundtrip)
  cert_fixture
  snapshot="$(backup_state)"
  validate_state_snapshot "$snapshot"
  printf '{}\n' >"$NODES_FILE"
  printf extra >"$CERT_DIR/extra.key"
  restore_snapshot "$snapshot"
  jq -e '.node.protocol == "anytls"' "$NODES_FILE" >/dev/null
  [ ! -e "$CERT_DIR/extra.key" ] || fail 'extra certificate survived exact restore'
  ;;
snapshot-corruption)
  snapshot="$(backup_state)"
  printf '{broken' >"$snapshot/nodes.json"
  before="$(sha256sum "$NODES_FILE")"
  reject restore_snapshot "$snapshot"
  eq "$before" "$(sha256sum "$NODES_FILE")"
  printf '{broken' >"$NODES_FILE"
  reject backup_state
  ;;
snapshot-cert-mismatch)
  cert_fixture
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$CERT_DIR/node.key" >/dev/null 2>&1
  reject backup_state
  rm "$CERT_DIR/node.key"
  reject backup_state
  ;;
snapshot-node-scalar|snapshot-secret-scalar|snapshot-multidoc|snapshot-reader-failure)
  snapshot="$(backup_state)"
  case "$2" in
    snapshot-node-scalar) printf '{"broken-node":7}\n' >"$snapshot/nodes.json" ;;
    snapshot-secret-scalar) printf '{"broken-secret":7}\n' >"$snapshot/secrets.json" ;;
    snapshot-multidoc) printf '{}\n{}\n' >"$snapshot/settings.json" ;;
    snapshot-reader-failure)
      jq() { case "$*" in *to_entries*) return 42 ;; *) command jq "$@" ;; esac; }
      ;;
  esac
  snapshot_manifest "$snapshot" >"$snapshot/snapshot.sha256"
  before="$(sha256sum "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE")"
  reject validate_state_snapshot "$snapshot"
  reject restore_snapshot "$snapshot"
  eq "$before" "$(sha256sum "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE")"
  ;;
snapshot-copy-failure)
  cp() { return 71; }
  reject backup_state
  eq 0 "$(find "$BASE_DIR/backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  ;;
fallback-live)
  command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
  acquire_lock
  owner="$LOCK_TICKET"
  [ -d "$owner" ] || fail 'owner ticket not published'
  touch -d '2000-01-01' "$LOCK_DIR_FALLBACK" "$owner"
  (LOCK_HELD=false; reject try_acquire_lock)
  [ -d "$owner" ] || fail 'live owner was reclaimed'
  release_lock
  [ ! -e "$owner" ] || fail 'fallback ticket not released'
  ;;
fallback-dead)
  command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
  mkdir "$LOCK_DIR_FALLBACK"
  printf '2147483000 boot 1\n' >"$LOCK_DIR_FALLBACK/owner"
  try_acquire_lock
  lock_owned_by_self
  release_lock
  ;;
fallback-ownerless-reap)
  command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
  mkdir "$LOCK_DIR_FALLBACK" "$LOCK_DIR_FALLBACK.reap"
  printf '2147483000 dead-boot 1\n' >"$LOCK_DIR_FALLBACK/owner"
  try_acquire_lock
  lock_owned_by_self
  release_lock
  ;;
fallback-kill-root|fallback-kill-chooser|fallback-kill-ticket)
  cut="$2"
  export TEST_ROOT ROOT_DIR cut
  bash -c '
    set -eEuo pipefail
    source "$ROOT_DIR/lib/env.sh"
    source "$ROOT_DIR/lib/storage.sh"
    command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
    mkdir() {
      command mkdir "$@" || return $?
      case "$cut:$*" in
        "fallback-kill-root:-p $LOCK_DIR_FALLBACK"|"fallback-kill-chooser:$LOCK_DIR_FALLBACK/ticket."*)
          : >"$TEST_ROOT/cut-ready"; kill -STOP "$BASHPID" ;;
      esac
    }
    mv() {
      command mv "$@" || return $?
      if [ "$cut" = fallback-kill-ticket ] && [[ "$*" == "$LOCK_DIR_FALLBACK/ticket."* ]]; then
        : >"$TEST_ROOT/cut-ready"; kill -STOP "$BASHPID"
      fi
    }
    try_acquire_lock
    exit 98' &
  child=$!
  for ((attempt=0; attempt<100; attempt++)); do [ ! -f "$TEST_ROOT/cut-ready" ] || break; sleep 0.03; done
  if [ ! -f "$TEST_ROOT/cut-ready" ]; then kill -KILL "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fail 'crash cut not reached'; fi
  kill -KILL "$child"
  wait "$child" 2>/dev/null || true
  command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
  try_acquire_lock
  lock_owned_by_self
  release_lock
  ;;
fallback-concurrent)
  export TEST_ROOT ROOT_DIR
  pids=()
  for ((worker=0; worker<5; worker++)); do
    bash -c '
      set -eEuo pipefail
      source "$ROOT_DIR/lib/env.sh"
      source "$ROOT_DIR/lib/storage.sh"
      command_exists() { [ "$1" != flock ] && command -v "$1" >/dev/null 2>&1; }
      for ((round=0; round<6; round++)); do
        tries=0
        until try_acquire_lock; do tries=$((tries+1)); [ "$tries" -lt 300 ] || exit 92; sleep 0.01; done
        if ! mkdir "$TEST_ROOT/critical"; then printf "overlap\n" >>"$TEST_ROOT/violations"; exit 93; fi
        printf "%s\n" "$BASHPID" >>"$TEST_ROOT/entries"
        sleep 0.01
        rmdir "$TEST_ROOT/critical"
        release_lock
      done' &
    pids+=("$!")
  done
  rc=0
  for child in "${pids[@]}"; do wait "$child" || rc=1; done
  eq 0 "$rc"
  [ ! -e "$TEST_ROOT/violations" ] || fail 'fallback allowed simultaneous owners'
  eq 30 "$(wc -l <"$TEST_ROOT/entries" | tr -d ' ')"
  ;;
inherited-lock)
  acquire_lock
  (reject try_acquire_lock; release_lock; [ "$LOCK_HELD" = true ])
  lock_owned_by_self
  release_lock
  ;;
pid-lifecycle)
  sleep_bin="$(command -v sleep)"
  binary="$(readlink -f "$sleep_bin")"
  "$sleep_bin" 30 &
  child=$!
  trap 'kill "$child" 2>/dev/null || true; rm -rf "$TEST_ROOT"' EXIT
  write_pid_file "$PID_FILE" "$child"
  pid_matches_binary_or_alive "$child" "$binary"
  kill_pid_file "$PID_FILE" /not-the-sleep-binary
  kill -0 "$child"
  write_pid_file "$PID_FILE" "$child"
  kill_pid_file "$PID_FILE" "$binary"
  wait "$child" 2>/dev/null || true
  reject kill -0 "$child" 2>/dev/null
  ;;
runtime-active-set)
  node_fixture; runtime_mock
  touch "$TEST_ROOT/on-active"
  capture_service_runtime_state "$TEST_ROOT/captured"
  touch "$TEST_ROOT/main-active" "$TEST_ROOT/off-active"
  rm "$TEST_ROOT/on-active"
  restore_service_runtime_state "$TEST_ROOT/captured"
  [ ! -e "$TEST_ROOT/main-active" ] || fail 'stopped main was started'
  [ ! -e "$TEST_ROOT/off-active" ] || fail 'stopped tunnel was started'
  [ -e "$TEST_ROOT/on-active" ] || fail 'active tunnel was not restored'
  ;;
bootstrap-valid|bootstrap-corrupt|bootstrap-recovery-failure)
  txn="$BASE_DIR/.script-update"
  mkdir -p "$txn/backup/lib"
  printf 'old_module_loaded=1\n' >"$txn/backup/lib/sample.sh"
  printf 'recovery_helper_loaded=1\n' >"$txn/recovery-functions.sh"
  (cd "$txn" && sha256sum recovery-functions.sh backup/lib/sample.sh >boot.sha256)
  : >"$txn/ready"
  SBM_MODULES=(env sample)
  recover_pending_transactions() { recovery_hook_called=1; }
  if [ "$2" = bootstrap-corrupt ]; then
    printf 'old_module_loaded=broken\n' >"$txn/backup/lib/sample.sh"
    reject sbm_load_all
    eq '' "${old_module_loaded:-}"
    eq '' "${recovery_helper_loaded:-}"
  elif [ "$2" = bootstrap-recovery-failure ]; then
    recover_pending_transactions() { return 42; }
    reject sbm_load_all
    trap 'rm -rf "$TEST_ROOT"' EXIT
  else
    sbm_load_all
    eq 1 "$recovery_hook_called"
    trap 'rm -rf "$TEST_ROOT"' EXIT
    eq 1 "$old_module_loaded"
    eq 1 "$recovery_helper_loaded"
  fi
  ;;
watchdog-recovery|watchdog-recovery-failure)
  node_fixture; runtime_mock
  touch "$TEST_ROOT/on-active"
  acquire_lock
  snapshot="$(backup_state)"
  begin_auto_install_transaction "$snapshot"
  wipe_records
  rm "$TEST_ROOT/on-active"
  release_lock
  # Execute an unchanged full watchdog copy. Its sibling bootstrap redirects paths
  # and installs host-side mocks through the real main require_root call.
  mkdir -p "$TEST_ROOT/watchdog/scripts" "$TEST_ROOT/watchdog/lib"
  cp "$ROOT_DIR/scripts/watchdog.sh" "$TEST_ROOT/watchdog/scripts/watchdog.sh"
  {
    cat <<'BOOTSTRAP'
BASE_DIR="$TEST_ROOT/state"
LIB_DIR="$TEST_ROOT/lib"
RUNTIME_DIR="$BASE_DIR/runtime"
CONFIG_FILE="$BASE_DIR/config.json"
LOG_DIR="$BASE_DIR/logs"
source "$ROOT_DIR/lib/env.sh"
sbm_load_all() {
  local module
  for module in io storage settings network service node-auto node-cmd; do source "$ROOT_DIR/lib/$module.sh"; done
}
BOOTSTRAP
    declare -f runtime_mock
    cat <<'BOOTSTRAP'
require_root() {
  runtime_mock
  ensure_log_rotation() { :; }
  reconcile_state() {
    [ ! -e "$BASE_DIR/.auto-transaction/ready" ] || return 99
    jq -e 'has("on") and has("off")' "$NODES_FILE" >/dev/null || return 99
    printf 'reconcile\n' >>"$EVENTS"
  }
  ensure_singbox() { printf 'ensure-main\n' >>"$EVENTS"; }
  ensure_argo_nodes() { printf 'ensure-argo\n' >>"$EVENTS"; }
  ensure_sub() { :; }
  socks5_whitelist_apply() { :; }
  reapply_net_tune_qdisc() { :; }
  write_metrics_line() { :; }
  if [ "$watchdog_mode" = watchdog-recovery-failure ]; then start_argo_node() { return 42; }; fi
}
BOOTSTRAP
  } >"$TEST_ROOT/watchdog/lib/env.sh"
  watchdog_mode="$2"
  export ROOT_DIR TEST_ROOT EVENTS watchdog_mode
  if [ "$2" = watchdog-recovery-failure ]; then
    if bash "$TEST_ROOT/watchdog/scripts/watchdog.sh"; then fail 'watchdog swallowed recovery failure'; fi
    [ -f "$BASE_DIR/.auto-transaction/ready" ] || fail 'failed watchdog removed recovery journal'
    if grep -qE '^(reconcile|ensure-)' "$EVENTS"; then fail 'watchdog read state after failed recovery'; fi
  else
    bash "$TEST_ROOT/watchdog/scripts/watchdog.sh"
    [ -e "$TEST_ROOT/on-active" ] && [ ! -e "$TEST_ROOT/off-active" ] && [ ! -e "$TEST_ROOT/main-active" ] || fail 'watchdog lost exact active set'
    grep -q '^reconcile$' "$EVENTS"
    grep -q '^ensure-main$' "$EVENTS"
    [ ! -e "$BASE_DIR/.auto-transaction" ] || fail 'watchdog did not consume journal'
  fi
  ;;
auto-alias-worker|auto-alias-substore|auto-alias-explicit)
  node_fixture; runtime_mock
  set_setting sub_machine kept-legacy-alias
  case "$2" in auto-alias-substore) sub_mode=substore ;; *) sub_mode=worker ;; esac
  sub_machine=""
  [ "$2" != auto-alias-explicit ] || sub_machine=new-explicit-alias
  DEFAULT_REALITY_SERVER=localhost DEFAULT_TLS_SERVER=localhost
  auto_has_node_env() { return 0; }
  auto_collect_specs() { printf 'socks5 1082\n'; }
  ensure_singbox_ready() { :; }
  apply_network_tune() { :; }
  tls_sni_auto() { printf localhost; }
  env_domain_or_default() { printf '%s' "$2"; }
  auto_try_port() { :; }
  auto_add_socks5() { :; }
  fw_auto_open_specs() { :; }
  render_config() { :; }
  reload_service() { :; }
  restart_all_argo_nodes() { :; }
  cleanup_unused_cloudflared() { :; }
  print_node_list() { :; }
  sub_enabled() { return 1; }
  sub_url_file() { printf '%s' "$TEST_ROOT/no-sub-url"; }
  auto_install ins
  if [ "$2" = auto-alias-explicit ]; then eq new-explicit-alias "$(get_setting sub_machine)"; else eq kept-legacy-alias "$(get_setting sub_machine)"; fi
  ;;
auto-zero)
  node_fixture; runtime_mock
  touch "$TEST_ROOT/main-active" "$TEST_ROOT/on-active"
  DEFAULT_REALITY_SERVER=localhost DEFAULT_TLS_SERVER=localhost
  auto_has_node_env() { return 0; }
  auto_collect_specs() { printf 'socks5 1080\n'; }
  ensure_singbox_ready() { :; }
  apply_network_tune() { :; }
  tls_sni_auto() { printf localhost; }
  env_domain_or_default() { printf '%s' "$2"; }
  auto_try_port() { return 1; }
  if auto_install rep; then fail 'added=0 unexpectedly committed'; fi
  jq -e 'has("on") and has("off")' "$NODES_FILE" >/dev/null
  [ -f "$TEST_ROOT/main-active" ] && [ -f "$TEST_ROOT/on-active" ] || fail 'runtime not restored'
  [ ! -f "$TEST_ROOT/off-active" ] || fail 'original stopped tunnel started'
  [ ! -d "$BASE_DIR/.auto-transaction" ] || fail 'successful rollback retained journal'
  release_lock
  ;;
auto-interrupted|auto-retry)
  node_fixture; runtime_mock
  touch "$TEST_ROOT/on-active"
  acquire_lock
  snapshot="$(backup_state)"
  begin_auto_install_transaction "$snapshot"
  wipe_records
  rm "$TEST_ROOT/on-active"
  if [ "$2" = auto-retry ]; then
    start_argo_node() { return 42; }
    reject rollback_auto_install
    [ -f "$BASE_DIR/.auto-transaction/ready" ] || fail 'failed recovery lost journal'
    start_argo_node() { touch "$TEST_ROOT/$1-active"; }
  fi
  release_lock
  _AUTO_ROLLBACK_DIR=""
  recover_pending_transactions
  jq -e 'has("on")' "$NODES_FILE" >/dev/null
  [ -f "$TEST_ROOT/on-active" ] && [ ! -f "$TEST_ROOT/off-active" ] || fail 'wrong active tunnel set'
  [ ! -d "$BASE_DIR/.auto-transaction" ] || fail 'recovery did not complete'
  ;;
auto-term)
  node_fixture; runtime_mock
  touch "$TEST_ROOT/main-active" "$TEST_ROOT/on-active"
  set +e
  (
    setup_common_traps
    acquire_lock
    snapshot="$(backup_state)"
    begin_auto_install_transaction "$snapshot"
    stop_service
    stop_argo_node on
    wipe_records
    kill -TERM "$BASHPID"
  )
  rc=$?
  set -e
  eq 143 "$rc"
  jq -e 'has("on") and has("off")' "$NODES_FILE" >/dev/null
  [ -f "$TEST_ROOT/main-active" ] && [ -f "$TEST_ROOT/on-active" ] || fail 'signal did not restore runtime'
  [ ! -f "$TEST_ROOT/off-active" ] || fail 'signal started stopped tunnel'
  [ ! -e "$BASE_DIR/.auto-transaction" ] || fail 'signal rollback retained journal'
  ;;
trap-exit|trap-err|trap-int|trap-term|trap-child)
  mode="$2"
  export TEST_ROOT EVENTS ROOT_DIR mode
  set +e
  bash -c '
    source "$ROOT_DIR/lib/env.sh"
    source "$ROOT_DIR/lib/storage.sh"
    setup_common_traps
    acquire_lock
    _AUTO_ROLLBACK_DIR=pending
    rollback_auto_install() { lock_owned_by_self || exit 91; printf "rollback\n" >>"$EVENTS"; _AUTO_ROLLBACK_DIR=""; }
    release_lock() { printf "release\n" >>"$EVENTS"; }
    case "$mode" in
      trap-exit) exit 9 ;;
      trap-err) false ;;
      trap-int) kill -INT "$BASHPID" ;;
      trap-term) kill -TERM "$BASHPID" ;;
      trap-child) (exit 0); exit 9 ;;
    esac'
  rc=$?
  set -e
  case "$mode" in trap-int) eq 130 "$rc" ;; trap-term) eq 143 "$rc" ;; *) [ "$rc" -ne 0 ] || fail 'lost failure exit' ;; esac
  eq $'rollback\nrelease' "$(cat "$EVENTS")"
  ;;
service-start-failure|service-nohup-dead|service-readiness|service-check)
  # This case deliberately enables readiness checks; keep the account/capability boundary local.
  prepare_service_permissions() { :; }
  create_systemd_units() { :; }
  mkdir -p "$TEST_ROOT/bin"
  printf '#!/usr/bin/env bash\nshift 6\nexec "$@"\n' >"$TEST_ROOT/bin/setpriv"
  chmod 0755 "$TEST_ROOT/bin/setpriv"
  export PATH="$TEST_ROOT/bin:$PATH"
  SINGBOX_BIN="$TEST_ROOT/core"
  printf '#!/usr/bin/env bash\n[ "$1" != check ] || exit "${CHECK_RC:-0}"\n' >"$SINGBOX_BIN"
  chmod +x "$SINGBOX_BIN"
  CHECK_RC=0; export CHECK_RC
  systemd_available() { [ "$mode" != service-nohup-dead ]; }
  openrc_available() { return 1; }
  systemctl() {
    printf '%s\n' "$1" >>"$EVENTS"
    case "$1" in stop) rm -f "$TEST_ROOT/main-active" ;; is-active) [ -f "$TEST_ROOT/main-active" ] ;; restart|start) [ "$mode" != service-start-failure ] || return 1; touch "$TEST_ROOT/main-active" ;; *) return 0 ;; esac
  }
  warn_if_bindv6only() { :; }
  socks5_whitelist_apply() { :; }
  go_mem_limit_value() { :; }
  go_gc_requested() { return 1; }
  sleep() { :; }
  verify_data_plane_ready() { return 1; }
  mode="$2"
  if [ "$mode" = service-check ]; then CHECK_RC=32; fi
  SBM_TEST_MODE=0
  reject start_service
  [ ! -f "$TEST_ROOT/main-active" ] || fail 'failed start left service running'
  if [ "$mode" = service-check ]; then eq '' "$(cat "$EVENTS")"; fi
  ;;
whitelist-*)
  socks5_wl_flag=1 socks5_ips='192.0.2.1,2001:db8::1'
  printf '{"socks":{"protocol":"socks5","port":1080}}\n' >"$NODES_FILE"
  iptables() { printf 'v4 %s\n' "$*" >>"$EVENTS"; [ "${fail_rule:-}" != "$1" ]; }
  ip6tables() { printf 'v6 %s\n' "$*" >>"$EVENTS"; [ "${fail_rule:-}" != "$1" ]; }
  case "$2" in
    whitelist-disabled) socks5_wl_flag=0; fail_rule=-L; socks5_whitelist_apply ;;
    whitelist-missing)
      command_exists() { [ "$1" != iptables ] && command -v "$1" >/dev/null 2>&1; }
      reject socks5_whitelist_apply ;;
    whitelist-ipv6-missing)
      if [ -e /proc/net/if_inet6 ]; then
        command_exists() { [ "$1" != ip6tables ] && command -v "$1" >/dev/null 2>&1; }
        reject socks5_whitelist_apply
      fi ;;
    whitelist-empty) socks5_ips=''; reject socks5_whitelist_apply; eq '' "$(cat "$EVENTS")" ;;
    whitelist-invalid) socks5_ips=invalid; reject socks5_whitelist_apply; eq '' "$(cat "$EVENTS")" ;;
    whitelist-rule-failure) fail_rule=-I; reject socks5_whitelist_apply ;;
    whitelist-families)
      socks5_whitelist_apply
      grep -q 'v4 -A .* -s 192.0.2.1 -j ACCEPT' "$EVENTS"
      if [ -e /proc/net/if_inet6 ]; then grep -q 'v6 -A .* -s 2001:db8::1 -j ACCEPT' "$EVENTS"; fi
      if grep -qE 'v4 -A .*2001:|v6 -A .*192\.0\.2' "$EVENTS"; then fail 'mixed firewall family'; fi
      grep -q -- '-p udp --dport 1080' "$EVENTS" ;;
  esac
  ;;
*) fail "unknown case: $2" ;;
esac
