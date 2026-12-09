#!/usr/bin/env bash
# Watchdog 静态守卫：执行段调用的每个 helper 必须在实际加载的模块里有定义。
# 背景：协议退役后若 watchdog 仍调用已删除的 helper，命令不存在会让整轮保活静默失效。
set -eEuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WATCHDOG="$ROOT/scripts/watchdog.sh"

modules_line="$(grep -E '^SBM_MODULES=\(' "$ROOT/lib/env.sh" | head -n1)"
modules="${modules_line#SBM_MODULES=(}"
modules="${modules%)}"
[ -n "$modules" ] || { echo 'FAIL: cannot parse SBM_MODULES' >&2; exit 1; }

files=("$WATCHDOG")
for module in $modules; do
  path="$ROOT/lib/${module}.sh"
  [ -f "$path" ] || { printf 'FAIL: loaded module missing: %s\n' "$module" >&2; exit 1; }
  files+=("$path")
done

BUILTINS=' if then else elif fi for while until do done case esac function return local export readonly declare typeset echo printf cd pwd test read set unset shift eval exec exit trap true false command builtin type hash mkdir rmdir rm cp mv ln ls cat head tail sed awk grep cut tr sort uniq wc tee touch chmod chown stat date sleep curl wget tar gzip xz find xargs mktemp install dirname basename realpath readlink id whoami systemctl service rc-service rc-update crontab journalctl openssl ss ip iptables sysctl python3 node jq dig nc timeout env sudo nohup kill pkill pgrep ps free df du uname arch getent hostname seq yes diff sha256sum base64 sync flock '

extract_calls() {
  awk '
    /^require_root[[:space:]]*$/ { body = 1 }
    body {
      line = $0
      gsub(/\|\||&&|;/, "\n", line)
      count = split(line, parts, "\n")
      for (i = 1; i <= count; i++) {
        step = parts[i]
        sub(/^[ \t]+/, "", step)
        sub(/^(if|elif|while|until|then|do|else)[ \t]+/, "", step)
        sub(/^![ \t]*/, "", step)
        if (step ~ /^[a-z][a-z0-9_]*\+?=/) continue
        if (match(step, /^[a-z][a-z0-9_]+/)) print substr(step, 1, RLENGTH)
      }
    }
  ' "$WATCHDOG"
}

checked=0
missing=0
while IFS= read -r name; do
  [ -n "$name" ] || continue
  [ "${#name}" -ge 4 ] || continue
  case " $BUILTINS " in *" $name "*) continue ;; esac
  if command -v "$name" >/dev/null 2>&1; then continue; fi
  checked=$((checked + 1))
  defined=0
  for file in "${files[@]}"; do
    if grep -qE "^[[:space:]]*(function[[:space:]]+)?${name}\(\)" "$file"; then defined=1; break; fi
  done
  if [ "$defined" -eq 0 ]; then
    printf 'FAIL watchdog calls undefined helper: %s\n' "$name" >&2
    missing=1
  fi
done < <(extract_calls | sort -u)
[ "$missing" -eq 0 ] || exit 1
printf 'PASS: SBM watchdog helpers all defined (%d checked)\n' "$checked"
