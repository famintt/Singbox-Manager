#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT/lib/resources.sh"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
export RESOURCE_PROC_ROOT="$TEMP/proc" RESOURCE_FS_ROOT="$TEMP/root"
mkdir -p "$RESOURCE_PROC_ROOT/self" "$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/child"
printf 'MemTotal: 1048576 kB\n' >"$RESOURCE_PROC_ROOT/meminfo"
printf '0::/parent/child\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf '1 0 0:1 / /sys/fs/cgroup rw - cgroup2 cgroup rw\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
printf max >"$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.max"
printf 268435456 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/memory.max"
printf 536870912 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/child/memory.max"
printf 67108864 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/child/memory.high"
[ "$(effective_memory_kb)" = 262144 ]
resource_memory_snapshot | grep -Fx 'pressure_kb=65536'
printf 134217728 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/child/memory.max"
[ "$(effective_memory_kb)" = 131072 ]
# A bind-mounted hierarchy with a non-root mount root.
printf '1 0 0:1 /parent /sys/fs/cgroup rw - cgroup2 cgroup rw\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
mkdir -p "$RESOURCE_FS_ROOT/sys/fs/cgroup/child"
printf 134217728 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/child/memory.max"
[ "$(effective_memory_kb)" = 131072 ]
# A namespaced process reports / although mountinfo shows its host group.
printf '0::/\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf 268435456 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.max"
[ "$(effective_memory_kb)" = 262144 ]
printf '5:cpu,memory:/parent/child\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf '1 0 0:1 / /sys/fs/cgroup rw - cgroup cgroup rw,memory\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
printf 9223372036854771712 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.limit_in_bytes"
printf 268435456 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/memory.limit_in_bytes"
printf 536870912 >"$RESOURCE_FS_ROOT/sys/fs/cgroup/parent/child/memory.limit_in_bytes"
[ "$(effective_memory_kb)" = 262144 ]
rm "$RESOURCE_PROC_ROOT/self/mountinfo"
[ "$(effective_memory_kb)" = 262144 ]
resource_memory_snapshot | grep -Fx 'status=unknown-or-partial'
printf 'resource audit: v2 parent/child/high, bind root, namespace, v1 unlimited, unknown passed\n'
# A normal bare-metal hierarchy can exempt the real root from memory limits.
# Its visible absence is not an unknown container limit.
printf '0::/\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf '1 0 0:1 / /sys/fs/cgroup rw - cgroup2 cgroup rw\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
rm -f "$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.max" "$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.limit_in_bytes"
[ "$(effective_memory_kb)" = 1048576 ]
resource_memory_snapshot | grep -Fx 'status=visible'
# An unrelated later mountinfo row must not replace the selected cgroup root.
printf '0::/container\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf '1 0 0:1 /container /sys/fs/cgroup rw - cgroup2 cgroup rw\n2 0 0:2 / /mnt rw - tmpfs tmpfs rw\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
mkdir -p "$RESOURCE_FS_ROOT/sys/fs/cgroup"; rm -f "$RESOURCE_FS_ROOT/sys/fs/cgroup/memory.max"
[ "$(effective_memory_kb)" = 262144 ]
resource_memory_snapshot | grep -Fx 'status=unknown-or-partial'
# The no-limit root exception applies only when the chosen cgroup mount itself is root.
printf '0::/\n' >"$RESOURCE_PROC_ROOT/self/cgroup"
printf '1 0 0:1 / /sys/fs/cgroup rw - cgroup2 cgroup rw\n2 0 0:2 /different /mnt rw - tmpfs tmpfs rw\n' >"$RESOURCE_PROC_ROOT/self/mountinfo"
[ "$(effective_memory_kb)" = 1048576 ]
resource_memory_snapshot | grep -Fx 'status=visible'
# A system without a mounted memory hierarchy uses the host capacity, too.
: >"$RESOURCE_PROC_ROOT/self/cgroup"
: >"$RESOURCE_PROC_ROOT/self/mountinfo"
[ "$(effective_memory_kb)" = 1048576 ]
printf 'resource audit: visible root without memory limits and no memory hierarchy passed\n'
