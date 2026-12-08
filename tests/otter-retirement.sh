#!/usr/bin/env bash
# shellcheck disable=SC1090,SC1091,SC2015,SC2317
set -eEuo pipefail
[[ $EUID -eq 0 ]] || { echo 'run this regression as root' >&2; exit 77; }
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d /tmp/sbm-otter-retirement.XXXXXX)"
cleanup_test_root() {
  if [ -n "${LIVE_PID:-}" ]; then
    kill -KILL "$LIVE_PID" 2>/dev/null || true
    wait "$LIVE_PID" 2>/dev/null || true
  fi
  rm -rf -- "$TEST_ROOT"
}
trap cleanup_test_root EXIT
export BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib" SBM_TEST_MODE=1
export OTTER_SYSTEMD_DIR="$TEST_ROOT/systemd" OTTER_RETIRE_ARCHIVE_DIR="$TEST_ROOT/archive"
source "$ROOT_DIR/lib/env.sh"
for module in storage settings network service node-auto node-cmd install; do source "$ROOT_DIR/lib/$module.sh"; done
init_storage
EVENTS="$TEST_ROOT/events"; : >"$EVENTS"
fail() { printf 'assertion: %s\n' "$*" >&2; exit 1; }
reject() { if "$@"; then fail "unexpected success: $*"; fi; }
reset_fixture() {
  rm -rf -- "$BASE_DIR" "$OTTER_SYSTEMD_DIR" "$OTTER_RETIRE_ARCHIVE_DIR"
  mkdir -p "$OTTER_SYSTEMD_DIR" "$BASE_DIR/otter/old" "$BASE_DIR/otter/bin"
  printf '%s\n' '{"old":{"protocol":"otter","port":1080},"keep":{"protocol":"vless-argo","port":1081}}' >"$NODES_FILE"
  printf '%s\n' '{"old":{"password":"old-secret"},"keep":{"password":"keep-secret"}}' >"$SECRETS_FILE"
  printf '%s\n' legacy-config >"$BASE_DIR/otter/old/server.toml"
  printf '%s\n' legacy-binary-placeholder >"$BASE_DIR/otter/bin/otter-server"
  chmod 700 "$BASE_DIR/otter/bin/otter-server"
  : >"$EVENTS"; FAIL_OTTER_STOP=0
}
unit_fixture() {
  cat >"$OTTER_SYSTEMD_DIR/otter-old.service" <<EOF
[Unit]
Description=Otter Proxy Server (old)
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ReadWritePaths=$BASE_DIR/otter/old
WorkingDirectory=$BASE_DIR/otter/old
ExecStart=$BASE_DIR/otter/bin/otter-server run --config $BASE_DIR/otter/old/server.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
}
systemd_mock() {
  systemd_available() { return 0; }
  systemctl() {
    local property name
    case "$1" in
      show)
        property="$3"; name="$5"
        case "$property" in
          LoadState) printf loaded ;;
          FragmentPath) printf '%s/%s' "$OTTER_SYSTEMD_DIR" "$name" ;;
          DropInPaths) : ;;
          ActiveState) if [ -f "$TEST_ROOT/otter-active" ]; then printf active; else printf inactive; fi ;;
          *) return 1 ;;
        esac ;;
      disable)
        [ "${2:-}" = --now ] || return 1
        printf '%s\n' "$*" >>"$EVENTS"
        [ "$FAIL_OTTER_STOP" != 1 ] || return 1
        rm -f -- "$TEST_ROOT/otter-active" ;;
      daemon-reload) printf 'daemon-reload\n' >>"$EVENTS" ;;
      *) return 1 ;;
    esac
  }
}
start_fake_otter_process() {
  local config="$1"
  shift
  cp "$(command -v bash)" "$BASE_DIR/otter/bin/otter-server" || fail 'could not prepare fake Otter executable'
  chmod 700 "$BASE_DIR/otter/bin/otter-server"
  cat >"$TEST_ROOT/run" <<'OTTER_RUN'
while :; do :; done
OTTER_RUN
  (
    cd "$TEST_ROOT" || exit 1
    exec "$BASE_DIR/otter/bin/otter-server" run --config "$config" "$@"
  ) &
  LIVE_PID=$!
  sleep 0.05
  [ "$(readlink "/proc/$LIVE_PID/exe")" = "$(readlink -f "$BASE_DIR/otter/bin/otter-server")" ] || fail 'fake Otter executable identity mismatch'
  [ "$(tr '\0' '\n' <"/proc/$LIVE_PID/cmdline")" = "$BASE_DIR/otter/bin/otter-server"$'\nrun\n--config\n'"$config"${1:+$'\n'"$1"} ] || fail 'fake Otter argv mismatch'
}
stop_fake_otter_process() {
  local pid="${LIVE_PID:-}"
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  LIVE_PID=''
}
passed=0
reset_fixture; unit_fixture; systemd_mock; touch "$TEST_ROOT/otter-active"
retire_legacy_otter
jq -e '((has("old") | not) and has("keep"))' "$NODES_FILE" >/dev/null
jq -e '((has("old") | not) and has("keep"))' "$SECRETS_FILE" >/dev/null
[ ! -e "$BASE_DIR/otter" ] && [ ! -e "$OTTER_SYSTEMD_DIR/otter-old.service" ] || fail 'successful retirement left artifacts'
archive="$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1"
[ "$(cat "$archive/complete")" = legacy-otter-v1 ] || fail 'completion marker missing'
(cd "$archive" && sha256sum -c manifest.sha256 >/dev/null)
tar -tf "$archive/otter.tar" | grep -Fxq 'otter/old/server.toml'
before="$(cat "$EVENTS")"; retire_legacy_otter; [ "$before" = "$(cat "$EVENTS")" ] || fail 'repeat retirement was not idempotent'
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock; touch "$TEST_ROOT/otter-active"; FAIL_OTTER_STOP=1
reject retire_legacy_otter
archive="$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1"
[ -f "$archive/ready" ] && [ ! -e "$archive/complete" ] || fail 'stop failure lost journal'
jq -e 'has("old")' "$NODES_FILE" >/dev/null
[ -d "$BASE_DIR/otter" ] && [ -f "$OTTER_SYSTEMD_DIR/otter-old.service" ] || fail 'stop failure removed data'
FAIL_OTTER_STOP=0; retire_legacy_otter
[ -f "$archive/complete" ] || fail 'stop retry did not complete'
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock; touch "$TEST_ROOT/otter-active"
eval "$(declare -f json_update | sed '1s/^json_update/json_update_real/')"
json_update() {
  if [ "$1" = "$SECRETS_FILE" ] && [ "${FAIL_SECRETS_UPDATE:-0}" = 1 ]; then return 1; fi
  json_update_real "$@"
}
FAIL_SECRETS_UPDATE=1; reject retire_legacy_otter
jq -e '((has("old") | not) and has("keep"))' "$NODES_FILE" >/dev/null
jq -e 'has("old") and has("keep")' "$SECRETS_FILE" >/dev/null
[ ! -e "$OTTER_SYSTEMD_DIR/otter-old.service" ] && [ -d "$BASE_DIR/otter" ] || fail 'partial record state unexpected'
archive="$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1"
[ -f "$archive/ready" ] && [ ! -e "$archive/complete" ] || fail 'partial update lost journal'
FAIL_SECRETS_UPDATE=0; retire_legacy_otter
jq -e '((has("old") | not) and has("keep"))' "$SECRETS_FILE" >/dev/null
[ ! -e "$BASE_DIR/otter" ] && [ -f "$archive/complete" ] || fail 'partial update retry did not complete'
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock
sed -i 's#^ExecStart=.*#ExecStart=/tmp/unrelated-service#' "$OTTER_SYSTEMD_DIR/otter-old.service"
reject retire_legacy_otter
[ -f "$OTTER_SYSTEMD_DIR/otter-old.service" ] && [ -d "$BASE_DIR/otter" ] || fail 'altered unit or data removed'
jq -e 'has("old")' "$NODES_FILE" >/dev/null
grep -q '^disable ' "$EVENTS" && fail 'altered unit was stopped'
passed=$((passed + 1))
reset_fixture; systemd_available() { return 1; }
printf '%s\n' "$BASHPID" >"$BASE_DIR/otter/old/pid"
reject retire_legacy_otter
jq -e 'has("old")' "$NODES_FILE" >/dev/null
[ -d "$BASE_DIR/otter" ] && [ -f "$BASE_DIR/otter/old/pid" ] || fail 'unknown PID identity removed data'
passed=$((passed + 1))
reset_fixture; systemd_available() { return 1; }
start_fake_otter_process "$BASE_DIR/otter/old/server.toml"
[ ! -e "$BASE_DIR/otter/old/pid" ] || fail 'missing-PID fixture unexpectedly has pid file'
retired_pid="$LIVE_PID"
retire_legacy_otter
wait "$retired_pid" 2>/dev/null || true
LIVE_PID=''
kill -0 "$retired_pid" 2>/dev/null && fail 'exact process without pidfile survived retirement'
[ ! -e "$BASE_DIR/otter" ] || fail 'missing-PID process blocked completed retirement'
passed=$((passed + 1))
reset_fixture; systemd_available() { return 1; }
printf 'external config\n' >"$TEST_ROOT/external.toml"
start_fake_otter_process "$TEST_ROOT/external.toml"
retire_legacy_otter
kill -0 "$LIVE_PID" 2>/dev/null || fail 'unrelated exact-executable process was stopped'
[ ! -e "$BASE_DIR/otter" ] || fail 'unrelated process blocked retirement'
stop_fake_otter_process
passed=$((passed + 1))
reset_fixture; systemd_available() { return 1; }
start_fake_otter_process "$BASE_DIR/otter/old/server.toml" extra-arg
ambiguous_pid="$LIVE_PID"
reject retire_legacy_otter
kill -0 "$ambiguous_pid" 2>/dev/null || fail 'ambiguous process was signaled'
[ -d "$BASE_DIR/otter" ] && jq -e 'has("old")' "$NODES_FILE" >/dev/null || fail 'ambiguous candidate did not fail closed'
stop_fake_otter_process
passed=$((passed + 1))
reset_fixture; systemd_available() { return 1; }
printf '%s\n' 2147483000 >"$BASE_DIR/otter/old/pid"
retire_legacy_otter
[ ! -e "$BASE_DIR/otter" ] || fail 'stale PID blocked retirement'
[ -f "$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1/complete" ] || fail 'stale PID migration incomplete'
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock
mv "$OTTER_SYSTEMD_DIR/otter-old.service" "$OTTER_SYSTEMD_DIR/singbox-manager-otter-old.service"
retire_legacy_otter
[ ! -e "$BASE_DIR/otter" ] && [ ! -e "$OTTER_SYSTEMD_DIR/singbox-manager-otter-old.service" ] || fail 'namespaced retirement left artifacts'
grep -Fxq 'disable --now singbox-manager-otter-old.service' "$EVENTS" || fail 'namespaced unit was not retired'
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock
mv "$OTTER_SYSTEMD_DIR/otter-old.service" "$OTTER_SYSTEMD_DIR/singbox-manager-otter-old.service"
sed -i 's#^ExecStart=.*#ExecStart=/tmp/unrelated-service#' "$OTTER_SYSTEMD_DIR/singbox-manager-otter-old.service"
reject retire_legacy_otter
[ -f "$OTTER_SYSTEMD_DIR/singbox-manager-otter-old.service" ] && [ -d "$BASE_DIR/otter" ] || fail 'foreign namespaced unit removed'
jq -e 'has("old")' "$NODES_FILE" >/dev/null
if grep -q '^disable ' "$EVENTS"; then fail 'foreign namespaced unit was stopped'; fi
archive="$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1"
tar -tf "$archive/systemd-units.tar" | grep -Fx 'singbox-manager-otter-old.service' >/dev/null
passed=$((passed + 1))
reset_fixture; unit_fixture; systemd_mock; FAIL_OTTER_STOP=1
reject retire_legacy_otter
archive="$OTTER_RETIRE_ARCHIVE_DIR/legacy-otter-v1"
printf tamper >>"$archive/nodes.json"
FAIL_OTTER_STOP=0; before="$(cat "$EVENTS")"; reject retire_legacy_otter
[ "$before" = "$(cat "$EVENTS")" ] || fail 'corrupt archive allowed service changes'
[ -d "$BASE_DIR/otter" ] && [ -f "$OTTER_SYSTEMD_DIR/otter-old.service" ] || fail 'corrupt archive removed data'
passed=$((passed + 1))
printf 'otter-retirement: %s scenarios passed\n' "$passed"
