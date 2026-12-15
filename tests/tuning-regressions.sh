#!/usr/bin/env bash
# Pure planning plus mocked sysctl writes; no kernel or service state changes.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/resources.sh"
source "$ROOT/lib/service.sh"
source "$ROOT/lib/tune.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
RESOURCE_DISABLE_OTHER_MANAGERS=1
NODES_FILE="$TEMP/nodes.json"
printf '{}\n' >"$NODES_FILE"
manager_env_or_setting() { case "$1" in go_gc) printf '%s' "${go_gc:-}" ;; net_tune_buffer_mb) printf '%s' "${buffer_override:-}" ;; net_tune_tcp_limit_output_bytes) printf '%s' "${output_override:-${2:-}}" ;; *) printf '%s' "${2:-}" ;; esac; }
effective_memory_kb() { printf '%s' "$NET_TUNE_MEM_KB"; }
node_meta_bulk() { printf '%s' "${fixture_inventory:-}"; }
sub_enabled() { return 1; }
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { :; }; print_ok() { :; }
getconf() { printf 4096; }
(
  unset NET_TUNE_MEM_KB
  effective_memory_kb() { printf 'probe\n' >>"$TEMP/capacity"; printf 131072; }
  net_tune_values
  [ "$(wc -l <"$TEMP/capacity")" -eq 1 ]
  id() { printf 0; }
  command_exists() { return 0; }
  net_tune_default_iface() { printf fixture; }
  tc() { printf 'qdisc fq quantum 18028 initial_quantum 90140\n'; }
  reapply_net_tune_qdisc
  [ "$(wc -l <"$TEMP/capacity")" -eq 1 ]
)
for mb in 64 128 256 512 1024 4096; do
  NET_TUNE_MEM_KB=$((mb * 1024))
  net_tune_values
  [ "$NET_TUNE_TCP_RMEM_MAX" = "$NET_TUNE_TCP_WMEM_MAX" ]
  [ "$NET_TUNE_TCP_RMEM_MAX" -le 67108864 ]
  [ "$NET_TUNE_SOCKET_DEFAULT_BYTES" -le 262144 ]
  [ "$NET_TUNE_UDP_MIN_BYTES" -ge 4096 ]
  [ "$NET_TUNE_UDP_MIN_BYTES" -le "$NET_TUNE_SOCKET_DEFAULT_BYTES" ]
  read -r low pressure max <<<"$NET_TUNE_TCP_MEM"
  [ "$low" -lt "$pressure" ] && [ "$pressure" -lt "$max" ]
  [ "$((max * 4096))" -le "$((mb * 1024 * 1024 / 8))" ]
  core="$(compute_go_mem_limit_mb core)"
  [ "$core" -ge 24 ] && [ "$core" -lt "$((mb * 3 / 4))" ]
done
NET_TUNE_MEM_KB=131072
net_tune_values
[ "$NET_TUNE_TCP_RMEM_MAX:$NET_TUNE_SOCKET_DEFAULT_BYTES:$NET_TUNE_UDP_MIN_BYTES:$NET_TUNE_NETDEV_BACKLOG:$NET_TUNE_SOMAXCONN:$NET_TUNE_TCP_MAX_SYN_BACKLOG:$NET_TUNE_TCP_LIMIT_OUTPUT_BYTES" = 4194304:65536:4096:1024:512:1024:1048576 ]
[ "$(resource_go_gc_value)" = 50 ]
output_override=4194304
net_tune_values
[ "$NET_TUNE_TCP_LIMIT_OUTPUT_BYTES" = 1048576 ]
unset output_override
buffer_override=999
[ "$(net_tune_buffer_mb)" = 4 ]
unset buffer_override
NET_TUNE_MEM_KB=1048576
buffer_override=008
[ "$(net_tune_buffer_mb)" = 8 ]
unset buffer_override
NET_TUNE_MEM_KB=000131072
[ "$(net_tune_mem_kb)" = 131072 ]
NET_TUNE_MEM_KB=262144
[ "$(resource_go_gc_value)" = 75 ]
NET_TUNE_MEM_KB=1048576
[ "$(resource_go_gc_value)" = 100 ]
go_gc=off
[ "$(resource_go_gc_value)" = off ]
unset go_gc
# Two tunnels on a 128 MiB machine stay inside the shared Go budget.
NET_TUNE_MEM_KB=131072
fixture_inventory=$'a\tvless-argo\t12000\ttemp\nb\tvless-argo\t12001\ttemp'
core="$(compute_go_mem_limit_mb core)"; argo="$(compute_go_mem_limit_mb argo)"
[ "$((core + argo * 2))" -le 81 ]
# Persistence and live application expose identical UDP and buffer values.
NET_TUNE_SYSCTL_FILE="$TEMP/sysctl.conf"
net_tune_values
write_net_tune_sysctl_file
grep -Fx 'net.ipv4.udp_rmem_min=4096' "$NET_TUNE_SYSCTL_FILE"
grep -Fx 'net.ipv4.udp_wmem_min=4096' "$NET_TUNE_SYSCTL_FILE"
sysctl() { printf '%s\n' "$*" >>"$TEMP/sysctl.log"; }
id() { printf 1; }
apply_sysctls
grep -Fx -- '-w net.core.rmem_max=4194304' "$TEMP/sysctl.log"
grep -Fx -- '-w net.ipv4.udp_rmem_min=4096' "$TEMP/sysctl.log"
grep -Fx -- '-w net.ipv4.udp_wmem_min=4096' "$TEMP/sysctl.log"
printf 'tuning: memory tiers, UDP minima, Go headroom, GC goals and sysctl parity passed\n'
# Every core supervisor and the shared cloudflared launcher receives the same
# calculated values, even when the manager inherits an unsafe parent GOGC.
SBM_TEST_MODE=1
BASE_DIR="$TEMP/base"; CONFIG_FILE="$TEMP/config.json"; CERT_DIR="$TEMP/certs"
LOG_DIR="$TEMP/logs"; RUNTIME_DIR="$TEMP/runtime"; LIB_DIR="$TEMP/lib"
SINGBOX_BIN="$TEMP/sing-box"; SERVICE_NAME=singbox-manager
WATCHDOG_TARGET="$TEMP/watchdog.sh"; WATCHDOG_SERVICE_NAME=singbox-manager-watchdog
WATCHDOG_TIMER_NAME=singbox-manager-watchdog.timer
SYSTEMD_SERVICE_FILE="$TEMP/core.service"
SYSTEMD_WATCHDOG_SERVICE_FILE="$TEMP/watchdog.service"
SYSTEMD_WATCHDOG_TIMER_FILE="$TEMP/watchdog.timer"
OPENRC_SERVICE_FILE="$TEMP/openrc-service"
PID_FILE="$TEMP/core.pid"
systemctl() { :; }
rc-update() { :; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
create_systemd_units
grep -Fx 'Environment=GOMEMLIMIT=48MiB' "$SYSTEMD_SERVICE_FILE"
grep -Fx 'Environment=GOGC=50' "$SYSTEMD_SERVICE_FILE"
create_openrc_units
grep -Fx '  export GOMEMLIMIT=48MiB' "$OPENRC_SERVICE_FILE"
grep -Fx '  export GOGC=50' "$OPENRC_SERVICE_FILE"
source "$ROOT/lib/argo.sh"
CLOUDFLARED_BIN="$TEMP/cloudflared"
cat >"$CLOUDFLARED_BIN" <<'BIN'
#!/usr/bin/env bash
printf '%s:%s\n' "$GOMEMLIMIT" "$GOGC" >"$TUNING_CHILD_ENV"
BIN
chmod 0755 "$CLOUDFLARED_BIN"
argo_edge_ip_version() { printf 4; }
exec_without_manager_lock() { exec "$@"; }
export TUNING_CHILD_ENV="$TEMP/child-env" GOGC=off
launch_cloudflared "$TEMP/cloudflared.log" --url http://127.0.0.1:12000 >/dev/null
wait "$CLOUDFLARED_LAST_PID"
[ "$(cat "$TUNING_CHILD_ENV")" = 16MiB:50 ]
unset GOGC
printf 'tuning: systemd, OpenRC and cloudflared receive planned Go environment passed\n'
