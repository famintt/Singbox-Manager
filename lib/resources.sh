#!/usr/bin/env bash
# Read-only resource discovery. Fixture roots never affect production defaults.
# memory.high is pressure information, never a hard capacity limit.
resource_memory_snapshot() (
  local proc="${RESOURCE_PROC_ROOT:-/proc}" fs="${RESOURCE_FS_ROOT:-}" host effective pressure=0 kind=none membership=''
  local _id controllers path line left right root mount fstype opts candidate='' best=-1 dir stop value kb found=0 unreadable=0
  host="$(awk '/^MemTotal:/ {print $2; exit}' "$proc/meminfo" 2>/dev/null)" || host=''
  [[ "$host" =~ ^[1-9][0-9]*$ ]] || host=131072
  effective="$host"
  if [ -r "$proc/self/cgroup" ] && [ -r "$proc/self/mountinfo" ]; then
    while IFS=: read -r _id controllers path; do
      case ",$controllers," in
        ,,) [ "$kind" = v1 ] || { kind=v2; membership="$path"; } ;;
        *,memory,*) kind=v1; membership="$path"; break ;;
      esac
    done <"$proc/self/cgroup"
    if [[ "$membership" == /* && "$membership" != *'/../'* && "$membership" != */.. ]]; then
      while IFS= read -r line; do
        [[ "$line" == *' - '* ]] || continue
        left="${line%% - *}"; right="${line#* - }"
        read -r _ _ _ root mount _ <<<"$left"
        read -r fstype _ opts <<<"$right"
        if [ "$kind" = v2 ]; then [ "$fstype" = cgroup2 ] || continue
        else
          [ "$fstype" = cgroup ] || continue
          [[ ",$opts," == *,memory,* ]] || continue
        fi
        root="$(printf '%b' "$root")"; mount="$(printf '%b' "$mount")"
        [[ "$mount" == /* && "$mount" != *$'\n'* && "$root" != *$'\n'* ]] || continue
        case "$membership" in
          "$root") path='' ;;
          "${root%/}/"*) path="${membership#"${root%/}"}" ;;
          /) path='' ;; # cgroup namespace root; mountinfo may show the host path
          *) continue ;;
        esac
        if [ "${#root}" -gt "$best" ]; then candidate="${fs}${mount%/}${path}"; stop="${fs}${mount%/}"; best="${#root}"; fi
      done <"$proc/self/mountinfo"
    fi
    if [ -n "$candidate" ]; then
      dir="$candidate"
      while :; do
        if [ "$kind" = v2 ]; then path=memory.max; else path=memory.limit_in_bytes; fi
        if [ -r "$dir/$path" ]; then
          found=1; value="$(cat "$dir/$path" 2>/dev/null)" || value=''
          # v1 unlimited values and values above the host capacity cannot constrain it.
          kb="$(awk -v v="$value" -v h="$effective" 'BEGIN {if(v ~ /^[0-9]+$/ && v>0 && v<h*1024) printf "%.0f",int(v/1024)}')"
          [ -z "$kb" ] || effective="$kb"
        else unreadable=1; fi
        if [ "$kind" = v2 ] && [ -r "$dir/memory.high" ]; then
          value="$(cat "$dir/memory.high" 2>/dev/null)" || value=''
          kb="$(awk -v v="$value" -v p="$pressure" 'BEGIN {if(v ~ /^[0-9]+$/ && v>0 && v<1152921504606846976 && (p==0 || v<p*1024)) printf "%.0f",int(v/1024)}')"
          [ -z "$kb" ] || pressure="$kb"
        fi
        [ "$dir" != "$stop" ] || break
        dir="${dir%/*}"
        case "$dir/" in "$stop/"*) ;; *) break ;; esac
      done
    fi
  fi
  if [ "$found" != 1 ]; then
    [ "$effective" -le 262144 ] || effective=262144
  fi
  [ "$effective" -gt 0 ] || effective=1
  printf 'host_kb=%s\neffective_kb=%s\npressure_kb=%s\nhierarchy=%s\npath=%s\n' "$host" "$effective" "$pressure" "$kind" "$membership"
  if [ "$found" = 1 ] && [ "$unreadable" = 0 ]; then printf 'status=visible\n'
  else printf 'status=unknown-or-partial\n'; fi
)

effective_memory_kb() {
  resource_memory_snapshot | awk -F= '$1=="effective_kb" {print $2}'
}
