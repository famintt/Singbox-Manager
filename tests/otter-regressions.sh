#!/usr/bin/env bash
# Actual Linux processes, exact argv and birth identities; no host service mutation.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
declare -a CHILDREN=()
cleanup() { local pid; for pid in "${CHILDREN[@]}"; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done; rm -rf -- "$TEMP"; }
trap cleanup EXIT
BASE_DIR="$TEMP/state"; SBM_TEST_MODE=1
SBM_TEST_OTTER_BINARY_BYPASS=1
source "$ROOT/lib/env.sh"
source "$ROOT/lib/argo.sh"
source "$ROOT/lib/otter.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
systemd_available() { return 1; }
mkdir -p "$(otter_bin_dir)" "$(otter_node_dir own)" "$(otter_node_dir other)"
cat >"$TEMP/stub.c" <<'C'
#include <unistd.h>
int main(void) { for (;;) pause(); }
C
cc -O2 "$TEMP/stub.c" -o "$(otter_server_bin)"
printf config >"$(otter_node_file own server.toml)"
printf config >"$(otter_node_file other server.toml)"
exec {LOCK_FD}>"$TEMP/lock"
flock "$LOCK_FD"
managed_spawn "$(otter_node_file own pid)" "$TEMP/own.log" "$(otter_server_bin)" run --config "$(otter_node_file own server.toml)"
read -r own birth <"$(otter_node_file own pid)"; CHILDREN+=("$own")
managed_wait_exec "$(otter_node_file own pid)" otter_proc_matches own || fail exact_exec
[ "$(managed_proc_birth "$own")" = "$birth" ] || fail birth
exec {LOCK_FD}>&-
flock -n "$TEMP/lock" true || fail inherited_lock
"$(otter_server_bin)" run --config "$(otter_node_file other server.toml)" >"$TEMP/other.log" 2>&1 &
other=$!; CHILDREN+=("$other")
sleep 0.1
! otter_proc_matches "$other" own || fail foreign_config
# Atomic replacement preserves running inode identities until the next restart.
printf '%s\n' '#!/bin/sh' 'echo otter-server 0.2.7' >"$TEMP/new-static"
TEST_STATIC_SUM="$(sha256sum "$TEMP/new-static" | awk '{print $1}')"
otter_static_sha256() { printf '%s\n' "$TEST_STATIC_SUM"; }
curl() { local out='' previous='' arg; for arg in "$@"; do [ "$previous" != -o ] || out="$arg"; previous="$arg"; done; cp "$TEMP/new-static" "$out"; }
SBM_TEST_OTTER_BINARY_BYPASS=0
! otter_binary_ready || fail stale_binary_ready
otter_install_binary >/dev/null || fail live_atomic_upgrade
otter_binary_ready || fail upgraded_binary_ready
kill -0 "$own" && kill -0 "$other" || fail upgrade_stopped_process
otter_proc_matches "$own" own && otter_proc_matches "$other" other || fail replaced_inode_identity
unset -f curl
sleep 60 & unrelated=$!; CHILDREN+=("$unrelated")
printf '%s\n' "$unrelated" >"$(otter_node_file own pid)"
otter_node_running own || fail legacy_shell_pid_adoption
otter_stop_node own || fail own_stop
! managed_proc_birth "$own" >/dev/null || fail own_survived
kill -0 "$other" && kill -0 "$unrelated" || fail unrelated_stopped
printf 'ExecStart=%s run --config %s\n' "$(otter_server_bin)" "$(otter_node_file own server.toml)" >"$TEMP/owned.service"
otter_unit_owned "$TEMP/owned.service" own || fail owned_unit
! otter_unit_owned "$TEMP/owned.service" other || fail foreign_unit
[ "$(otter_unit_name own)" = singbox-manager-otter-own ] || fail namespace
ln -s "$TEMP/owned.service" "$TEMP/link.service"
! otter_unit_owned "$TEMP/link.service" own || fail unit_symlink
# Exercise the systemd publication branch without contacting a host manager.
systemd_available() { return 0; }
otter_service_unit() { printf '%s/%s.service\n' "$TEMP" "$(otter_unit_name "$1")"; }
node_value() { printf 18080; }
otter_node_running() { return 1; }
otter_node_ready() { return 0; }
otter_compat_required() { return 1; }
systemctl() { printf '%s\n' "$*" >>"$TEMP/systemctl.calls"; }
otter_start_node own || fail systemd_publish
otter_unit_owned "$(otter_service_unit own)" own || fail systemd_exact_unit
grep -Fxq 'enable --now singbox-manager-otter-own.service' "$TEMP/systemctl.calls" || fail systemd_enable
! compgen -G "$(otter_service_unit own).*" >/dev/null || fail unit_temp_leak
printf foreign >"$(otter_service_unit own)"
! otter_start_node own || fail systemd_foreign_overwrite
printf 'otter-regressions: atomic systemd publication and foreign-unit refusal passed\n'
printf 'otter-regressions: exact binary/config, stale PID adoption, birth identity, lock release, foreign process/unit and symlink isolation passed\n'
