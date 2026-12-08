#!/usr/bin/env bash
# Isolated fault injection; no network, root, real services, or production paths.
# Globals below are consumed by functions in the sourced modules.
# shellcheck disable=SC2034
set -eEuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=../lib/io.sh
source "$ROOT/lib/io.sh"
# shellcheck source=../lib/install.sh
source "$ROOT/lib/install.sh"
# shellcheck source=../lib/argo.sh
source "$ROOT/lib/argo.sh"
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { :; }
print_ok() { :; }
print_info() { :; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "$3"; }
ACTIVE=1
ACTIVE_TAGS=old-tunnel
capture_service_runtime_state() {
  printf '%s\n' "$ACTIVE" >"$1/service-active"
  printf '%s\n' "$ACTIVE_TAGS" >"$1/argo-active-tags"
}
restore_service_runtime_state() {
  if [ "${FAIL_HEALTH:-0}" = 1 ]; then FAIL_HEALTH=0; return 1; fi
  ACTIVE="$(cat "$1/service-active")"
  ACTIVE_TAGS="$(cat "$1/argo-active-tags")"
}
iter_node_tags() { printf 'old-tunnel\nnew-tunnel\n'; }
stop_argo_node() { :; }
acquire_lock() { :; }
release_lock() { :; }
ensure_sub() { :; }
fixture() {
  local name="$1" path
  CASE="$WORK/$name"
  mkdir -p "$CASE"
  BASE_DIR="$CASE/base"; LIB_DIR="$CASE/lib"; INSTALL_BIN="$CASE/bin/sbm"
  MTP_BIN_PATH="$CASE/bin/mtp"; MTP_BIN="$MTP_BIN_PATH"
  UPSTREAM_ENV="$LIB_DIR/upstream.env"; WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"
  WATCHDOG_PATH="$WATCHDOG_TARGET"; NODES_FILE="$BASE_DIR/nodes.json"
  CONFIG_FILE="$BASE_DIR/config.json"; SETTING_FILE="$BASE_DIR/settings.json"
  SECRETS_FILE="$BASE_DIR/secrets.json"; CERT_DIR="$BASE_DIR/certs"
  SINGBOX_BIN="$CASE/bin/sing-box"; CLOUDFLARED_BIN="$CASE/bin/cloudflared"
  SYSTEMD_SERVICE_FILE="$CASE/units/main"; SYSTEMD_WATCHDOG_SERVICE_FILE="$CASE/units/watchdog"
  SYSTEMD_WATCHDOG_TIMER_FILE="$CASE/units/timer"; OPENRC_SERVICE_FILE="$CASE/units/openrc"
  mkdir -p "$LIB_DIR" "$BASE_DIR" "$CERT_DIR" "$CASE/bin" "$CASE/units"
  for path in "$LIB_DIR/a.sh" "$LIB_DIR/legacy.sh" "$UPSTREAM_ENV" "$WATCHDOG_TARGET" "$INSTALL_BIN" "$MTP_BIN_PATH" "$NODES_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$SECRETS_FILE" "$CERT_DIR/cert.pem" "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$OPENRC_SERVICE_FILE"; do
    printf 'old:%s\n' "${path##*/}" >"$path"
    chmod 600 "$path"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' >"$SINGBOX_BIN"
  chmod 755 "$SINGBOX_BIN"
  GENERATION="$CASE/candidate"
  mkdir -p "$GENERATION/lib" "$GENERATION/metadata" "$GENERATION/scripts"
  printf '#!/usr/bin/env bash\nSCRIPT_VERSION="2.1.0"\n' >"$GENERATION/sb.sh"
  cp "$GENERATION/sb.sh" "$GENERATION/mtp.sh"
  printf '#!/usr/bin/env bash\n: new-watchdog\n' >"$GENERATION/scripts/watchdog.sh"
  printf ': bootstrap-env\n' >"$GENERATION/lib/env.sh"
  printf ': new-a\n' >"$GENERATION/lib/a.sh"
  printf ': new-module\n' >"$GENERATION/lib/new.sh"
  printf 'SINGBOX_VERSION="v1.14.0"\n' >"$GENERATION/metadata/upstream.env"
  printf 'v2.1.0\n' >"$GENERATION/VERSION"
  ACTIVE=1; ACTIVE_TAGS=old-tunnel; FAIL_HEALTH=0
  _INSTALL_ROLLBACK_DIR=""; _INSTALL_TRANSACTION_OWNER=""
}
manifest() {
  (cd "$CASE" && find base lib bin units -path 'base/.script-update' -prune -o -printf '%p %y %m\n' | sort)
  (cd "$CASE" && find base lib bin units -path 'base/.script-update' -prune -o -type f -exec sha256sum {} + | sort)
}
# A failed required snapshot never publishes ready or mutates installed files.
fixture snapshot-failure
before="$(manifest)"
cp() { [ "$1" != -a ] || [ "${3:-}" != "$INSTALL_BIN" ] || return 1; command cp "$@"; }
if begin_script_update_transaction; then fail 'snapshot failure accepted'; fi
unset -f cp
assert_eq "$(manifest)" "$before" 'snapshot failure changed files'
[ ! -e "$BASE_DIR/.script-update/ready" ] || fail 'incomplete snapshot ready'
echo 'PASS snapshot failure is closed'

# Fail each native file write, including late watchdog/mtp/entry replacements.
original_install="$(declare -f install_atomic)"
for failure in 1 2 3 4 5 6 7; do
  fixture "write-$failure"
  before="$(manifest)"
  begin_script_update_transaction
  calls=0
  install_atomic() { calls=$((calls + 1)); [ "$calls" != "$failure" ] || return 1; command install -m "$3" "$1" "$2"; }
  if install_project_generation "$GENERATION"; then fail "write $failure accepted"; fi
  eval "$original_install"
  rollback_script_update
  assert_eq "$(manifest)" "$before" "write $failure rollback"
  [ ! -e "$LIB_DIR/new.sh" ] || fail 'new module survived rollback'
done
echo 'PASS all seven file-write failure points restore exact contents/modes/absence'

fixture late-rollback
before="$(manifest)"
begin_script_update_transaction
install_project_generation "$GENERATION"
[ ! -e "$LIB_DIR/legacy.sh" ] || fail 'obsolete module not removed'
printf 'new-data\n' >"$NODES_FILE"
printf 'new-core\n' >"$SINGBOX_BIN"
printf 'new-cloud\n' >"$CLOUDFLARED_BIN"
rollback_script_update
assert_eq "$(manifest)" "$before" 'late full rollback'
echo 'PASS late rollback restores data/binaries and prunes added files'

# update_script must use this release mtp, preserve stopped state, and gate commit.
install_release_bundle() { begin_script_update_transaction && install_project_generation "$GENERATION"; }
for activity in 0 1; do
  fixture "health-$activity"
  ACTIVE="$activity"; ACTIVE_TAGS=""; before="$(manifest)"; FAIL_HEALTH=1
  if update_script v2.1.0; then fail 'health failure committed'; fi
  assert_eq "$(manifest)" "$before" 'health rollback files'
  assert_eq "$ACTIVE" "$activity" 'original activity restored'
  [ ! -e "$BASE_DIR/.script-update/ready" ] || fail 'successful rollback marker retained'
done
fixture successful-update
ACTIVE=0; ACTIVE_TAGS=""; SOURCE_ROOT="$CASE/incorrect-source"
update_script v2.1.0
cmp "$MTP_BIN_PATH" "$GENERATION/mtp.sh" || fail 'mtp mixed generation'
assert_eq "$ACTIVE" 0 'stopped service was started'
[ ! -e "$BASE_DIR/.script-update/ready" ] || fail 'commit kept ready'
echo 'PASS update health gate, exact original activity, and same-generation mtp'

for boot_file in backup/lib/a.sh recovery-functions.sh recovery-context.sh; do
  fixture "boot-${boot_file##*/}"
  before="$(manifest)"
  begin_script_update_transaction
  (cd "$BASE_DIR/.script-update" && sha256sum -c boot.sha256 >/dev/null)
  printf '\ncorruption\n' >>"$BASE_DIR/.script-update/$boot_file"
  if (cd "$BASE_DIR/.script-update" && sha256sum -c boot.sha256 >/dev/null 2>&1); then fail 'corrupt boot file accepted'; fi
  rollback_script_update
  assert_eq "$(manifest)" "$before" 'boot corruption changed installed files'
done
echo 'PASS boot manifest covers old libraries and persisted recovery functions'

fixture corrupt-snapshot
begin_script_update_transaction
printf x >>"$BASE_DIR/.script-update/snapshot.tar"
printf changed >"$INSTALL_BIN"
if rollback_script_update; then fail 'corrupt snapshot accepted'; fi
assert_eq "$(cat "$INSTALL_BIN")" changed 'corrupt snapshot changed target'
[ -f "$BASE_DIR/.script-update/ready" ] || fail 'corrupt snapshot lost recovery marker'
echo 'PASS corrupt snapshot is retained without restoration writes'

# Load the real standalone installer without main/root guard for fixture-only tests.
awk '/^if \[ "\$\{EUID/ {skip=1} skip && /^fi$/ {skip=0; next} !skip && $0 != "main \"$@\"" {print}' "$ROOT/install.sh" >"$WORK/installer-functions.sh"
# Dedicated child preserves the actual installer EXIT/INT/TERM traps.
cat >"$WORK/interrupted.sh" <<'CHILD'
set -eEuo pipefail
source "$INSTALLER_FUNCTIONS"
begin_script_update_transaction
writes=0
install_atomic() {
  writes=$((writes+1))
  command install -m "$3" "$1" "$2" || return 1
  [ "$writes" != 4 ] || kill -s "$SIGNAL" "$$"
}
install_project_generation "$GENERATION"
exit 99
CHILD
for signal in INT TERM KILL; do
  fixture "signal-$signal"; before="$(manifest)"
  export BASE_DIR LIB_DIR INSTALL_BIN MTP_BIN MTP_BIN_PATH SINGBOX_BIN CLOUDFLARED_BIN SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE GENERATION
  export INSTALLER_FUNCTIONS="$WORK/installer-functions.sh" SIGNAL="$signal"
  if bash "$WORK/interrupted.sh" >"$CASE/child.log" 2>&1; then fail "signal $signal succeeded"; else status=$?; fi
  case "$signal:$status" in INT:130|TERM:143|KILL:137) ;; *) fail "wrong interruption status $signal:$status" ;; esac
  if [ "$signal" = KILL ]; then
    [ -f "$BASE_DIR/.script-update/ready" ] || fail 'kill lost persistent marker'
    INSTALLER_FUNCTIONS="$WORK/installer-functions.sh" bash -c 'source "$INSTALLER_FUNCTIONS"; recover_script_update_transaction' >"$CASE/recover.log" 2>&1
  fi
  assert_eq "$(manifest)" "$before" "signal $signal rollback"
done
echo 'PASS installer INT/TERM rollback and KILL next-process recovery'

# Optional historical acceptance uses a prepared local checkout; never invoke Git.
if [ -n "${SBM_LEGACY_SOURCE_ROOT:-}" ]; then
legacy_source="${SBM_LEGACY_SOURCE_ROOT%/}"
[ -d "$legacy_source/lib" ] && [ -f "$legacy_source/sb.sh" ] || fail 'legacy source fixture missing'
mkdir -p "$WORK/legacy/scripts" "$WORK/current/lib" "$WORK/current/metadata" "$WORK/current/scripts"
command cp -a "$legacy_source/lib" "$legacy_source/metadata" "$legacy_source/sb.sh" "$legacy_source/mtp.sh" "$WORK/legacy/"
command cp "$legacy_source/scripts/watchdog.sh" "$WORK/legacy/scripts/"
command cp -a "$ROOT/lib/." "$WORK/current/lib/"
command cp "$ROOT/sb.sh" "$ROOT/mtp.sh" "$ROOT/VERSION" "$WORK/current/"
command cp "$ROOT/metadata/upstream.env" "$WORK/current/metadata/"
command cp "$ROOT/scripts/watchdog.sh" "$WORK/current/scripts/"
cat >"$WORK/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
case "$1" in
is-active) [ "$(cat "$SERVICE_STATE")" = 1 ] ;;
stop) printf '0\n' >"$SERVICE_STATE" ;;
restart|start) printf '1\n' >"$SERVICE_STATE" ;;
*) exit 0 ;;
esac
SYSTEMCTL
chmod 755 "$WORK/systemctl"
legacy_fixture() {
  fixture "$1"
  command cp -a "$WORK/legacy/lib/." "$LIB_DIR/"
  # cp -a also copies the checkout directory mode; installed libraries are private.
  chmod 700 "$LIB_DIR"
  command cp "$WORK/legacy/metadata/upstream.env" "$UPSTREAM_ENV"
  command cp "$WORK/legacy/sb.sh" "$INSTALL_BIN"
  command cp "$WORK/legacy/mtp.sh" "$MTP_BIN_PATH"
  command cp "$WORK/legacy/scripts/watchdog.sh" "$WATCHDOG_TARGET"
  # Only the service-manager boundary is local; old modules/entry/loader stay real.
  printf '\nsystemd_available() { return 0; }\nopenrc_available() { return 1; }\n' >>"$LIB_DIR/service.sh"
  printf '\nprepare_service_permissions() { :; }\ncreate_systemd_units() { :; }\n' >>"$LIB_DIR/service.sh"
  for path in "$NODES_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$SECRETS_FILE"; do printf '{}\n' >"$path"; done
  mkdir -p "$BASE_DIR/logs" "$BASE_DIR/runtime"
  : >"$BASE_DIR/.lock"; chmod 600 "$BASE_DIR/.lock"
  SERVICE_STATE="$CASE/service-state"; printf '0\n' >"$SERVICE_STATE"
  export SERVICE_STATE
  GENERATION="$WORK/current"
  export ROOT BASE_DIR LIB_DIR INSTALL_BIN MTP_BIN MTP_BIN_PATH UPSTREAM_ENV WATCHDOG_TARGET WATCHDOG_PATH SINGBOX_BIN CLOUDFLARED_BIN SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE GENERATION
}
cat >"$WORK/legacy-interrupted.sh" <<'LEGACY'
set -eEuo pipefail
SOURCE_ROOT="$ROOT"
# shellcheck source=../lib/env.sh
source "$ROOT/lib/env.sh"
# shellcheck source=../metadata/upstream.env
source "$ROOT/metadata/upstream.env"
sbm_load_all
PID_FILE="$BASE_DIR/runtime/sing-box.pid"
SERVICE_NAME=fixture-service
WATCHDOG_SERVICE_NAME=fixture-watchdog
WATCHDOG_TIMER_NAME=fixture-timer
systemd_available() { return 0; }
openrc_available() { return 1; }
acquire_lock
begin_script_update_transaction
eval "$(declare -f install_atomic | sed '1s/install_atomic/original_install_atomic/')"
writes=0
install_atomic() {
  original_install_atomic "$@" || return 1
  writes=$((writes+1))
  [ "$writes" != "$KILL_POINT" ] || kill -KILL "$$"
}
install_project_generation "$GENERATION"
exit 99
LEGACY
writes_total=$(( $(find "$WORK/current/lib" -name '*.sh' -type f | wc -l) + 4 ))
for point in $(seq 1 "$writes_total"); do
  legacy_fixture "legacy-$point"; before="$(manifest)"
  if PATH="$WORK:$PATH" KILL_POINT="$point" bash "$WORK/legacy-interrupted.sh" >"$CASE/child.log" 2>&1; then fail 'legacy interrupt succeeded'; else status=$?; fi
  [ "$status" = 137 ] || { cat "$CASE/child.log" >&2; fail "legacy kill status $point: $status"; }
  [ -f "$BASE_DIR/.script-update/ready" ] || fail 'legacy kill lost journal'
  PATH="$WORK:$PATH" SBM_TEST_MODE=1 bash "$INSTALL_BIN" >"$CASE/boot.log" 2>&1 || { cat "$CASE/boot.log" >&2; fail "legacy boot $point"; }
  [ ! -f "$BASE_DIR/.script-update/ready" ] || fail "legacy boot retained journal $point"
  assert_eq "$(manifest)" "$before" "legacy bootstrap exact restore $point"
done
echo "PASS real 2.1.0 loader recovers after all $writes_total generation write boundaries"
for activity in 0 1; do
  legacy_fixture "cross-installer-$activity"; printf '%s\n' "$activity" >"$SERVICE_STATE"; before="$(manifest)"
  if PATH="$WORK:$PATH" KILL_POINT=4 bash "$WORK/legacy-interrupted.sh" >"$CASE/child.log" 2>&1; then fail 'cross-entry interrupt succeeded'; else status=$?; fi
  [ "$status" = 137 ] || { cat "$CASE/child.log" >&2; fail "cross-entry kill status: $status"; }
  PATH="$WORK:$PATH" INSTALLER_FUNCTIONS="$WORK/installer-functions.sh" bash -c 'source "$INSTALLER_FUNCTIONS"; recover_script_update_transaction' >"$CASE/recover.log" 2>&1 || { cat "$CASE/recover.log" >&2; fail 'standalone runtime-managed recovery'; }
  [ ! -f "$BASE_DIR/.script-update/ready" ] || fail 'standalone retained valid journal'
  assert_eq "$(cat "$SERVICE_STATE")" "$activity" 'standalone original activity'
  assert_eq "$(manifest)" "$before" 'standalone cross-entry exact restore'
done
echo 'PASS standalone installer loads verified old runtime context and restores active/inactive states'
else
  printf 'SKIP historical loader acceptance: set SBM_LEGACY_SOURCE_ROOT to a prepared local 2.1.0 source tree\n'
fi

# Corrupt/incompatible candidates must leave installed binaries byte-identical.
fixture candidates
SINGBOX_VERSION=v1.14.0; SINGBOX_VERSION_PLAIN=1.14.0
declare -A SINGBOX_ASSET=([amd64]=core.tar.gz) SINGBOX_SHA256=()
declare -A CLOUDFLARED_ASSET=([amd64]=cloudflared-linux-amd64) CLOUDFLARED_SHA256=()
detect_arch() { printf amd64; }
download_file_multi() { command cp "$CANDIDATE" "$1"; }
mkdir -p "$CASE/core"
printf '#!/usr/bin/env bash\nexit 7\n' >"$CASE/core/sing-box"
chmod 755 "$CASE/core/sing-box"
tar -czf "$CASE/bad-core.tar.gz" -C "$CASE/core" sing-box
CANDIDATE="$CASE/bad-core.tar.gz"; SINGBOX_SHA256[amd64]="$(sha256_file "$CANDIDATE")"
old_core="$(sha256_file "$SINGBOX_BIN")"
if install_singbox_core; then fail 'unrunnable core accepted'; fi
assert_eq "$(sha256_file "$SINGBOX_BIN")" "$old_core" 'core replaced before runtime check'
printf '#!/usr/bin/env bash\nprintf "sing-box version 1.14.0\\n"\n' >"$CASE/core/sing-box"
tar -czf "$CASE/good-core.tar.gz" -C "$CASE/core" sing-box
CANDIDATE="$CASE/good-core.tar.gz"; SINGBOX_SHA256[amd64]="$(sha256_file "$CANDIDATE")"
install_singbox_core
printf old-cloud >"$CLOUDFLARED_BIN"
old_cloud="$(sha256_file "$CLOUDFLARED_BIN")"
printf '#!/usr/bin/env bash\nprintf "cloudflared version 2026.8.3\\n"\n' >"$CASE/cloud-candidate"
CANDIDATE="$CASE/cloud-candidate"; expected="$(sha256_file "$CANDIDATE")"
CLOUDFLARED_ALLOW_RUNTIME_VERIFY=1
if install_cloudflared_candidate 2026.8.3 "" runtime cloudflared-linux-amd64; then fail 'runtime downgrade accepted'; fi
wrong_digest="$(printf '0%.0s' {1..64})"
if install_cloudflared_candidate 2026.8.3 "$wrong_digest" sha256 cloudflared-linux-amd64; then fail 'bad SHA accepted'; fi
if install_cloudflared_candidate 2026.9.9 "$expected" sha256 cloudflared-linux-amd64; then fail 'wrong version accepted'; fi
assert_eq "$(sha256_file "$CLOUDFLARED_BIN")" "$old_cloud" 'invalid cloud candidate replaced target'
command cp "$CANDIDATE" "$CASE/failing-cloud"
printf '\nexit 42\n' >>"$CASE/failing-cloud"
CANDIDATE="$CASE/failing-cloud"; failing_digest="$(sha256_file "$CANDIDATE")"
if install_cloudflared_candidate 2026.8.3 "$failing_digest" sha256 cloudflared-linux-amd64; then fail 'failed cloud version command accepted'; fi
assert_eq "$(sha256_file "$CLOUDFLARED_BIN")" "$old_cloud" 'failed cloud command replaced target'
CANDIDATE="$CASE/cloud-candidate"
install_cloudflared_candidate 2026.8.3 "$expected" sha256 cloudflared-linux-amd64
# Compatibility metadata interface is API-free and fail-closed for unpinned versions.
CLOUDFLARED_FALLBACK_VERSION=2026.8.3; CLOUDFLARED_VERSION=2026.9.9
if cloudflared_latest_info cloudflared-linux-amd64; then fail 'unpinned cloud version accepted without SHA'; fi
echo 'PASS binary preflight and mandatory cloudflared SHA/version pairing'
fixture preflight
before="$(manifest)"
if validate_project_generation "$GENERATION" v2.1.0; then fail 'missing required modules accepted'; fi
for module in env io fmt storage dependency settings network cert render links node-add node-spec node-auto node-cmd argo resources tune service sub sub-report install menu cli-add cli; do
  printf ': fixture-module\n' >"$GENERATION/lib/$module.sh"
done
validate_project_generation "$GENERATION" v2.1.0
printf 'if then\n' >"$GENERATION/lib/menu.sh"
if validate_project_generation "$GENERATION" v2.1.0 2>/dev/null; then fail 'invalid candidate syntax accepted'; fi
assert_eq "$(manifest)" "$before" 'preflight changed installed files'
mkdir -p "$CASE/unsafe"
ln -s "$INSTALL_BIN" "$CASE/unsafe/link"
tar -czf "$CASE/unsafe.tar.gz" -C "$CASE/unsafe" .
if validate_project_archive "$CASE/unsafe.tar.gz"; then fail 'symlink archive accepted'; fi
echo 'PASS required-module, syntax, and unsafe-archive preflight'
echo 'update-transactions: all checks passed'
