#!/usr/bin/env bash
# 依赖归属回执：记录本管理器安装/落地的二进制与系统包，卸载时只回收
# “确实由我们安装、且落地后未被替换”的对象。
#
# 设计要点：
# - 回执写在 ${BASE_DIR}/dependencies.tsv，kind 为 binary 或 package；
# - binary 记录绝对路径 + 落地时 sha256，卸载时哈希不一致即视为被替换/升级，
#   保留文件并告警，绝不盲删；
# - package 记录安装前的基线（present/absent）。只有基线为 absent 说明是
#   我们带来的，才允许在 DEPENDENCY_PURGE_PACKAGES=1 时移除，默认不动系统包；
# - 回执缺失（旧版本安装）时不改变原有行为，仍按字面量路径清理自有文件。

# 卸载时 BASE_DIR 会先被删除，回执必须能在删除前转存到临时路径。
dependency_receipt_file() { printf '%s' "${SBM_DEPENDENCY_RECEIPT_FILE:-${BASE_DIR}/dependencies.tsv}"; }
dependency_baseline_file() { printf '%s' "${SBM_DEPENDENCY_BASELINE_FILE:-${BASE_DIR}/dependencies.baseline}"; }

dependency_pm() {
  local pm
  for pm in apt-get apk dnf yum zypper pacman; do
    if command_exists "$pm"; then
      case "$pm" in
        apt-get) printf 'apt' ;;
        *) printf '%s' "$pm" ;;
      esac
      return 0
    fi
  done
  return 1
}

dependency_pkg_present() {
  local pkg="$1" pm
  [ -n "$pkg" ] || return 1
  pm="$(dependency_pm 2>/dev/null)" || return 1
  case "$pm" in
    apt) dpkg -s "$pkg" >/dev/null 2>&1 ;;
    apk) apk info -e "$pkg" >/dev/null 2>&1 ;;
    dnf|yum|zypper) rpm -q "$pkg" >/dev/null 2>&1 ;;
    pacman) pacman -Q "$pkg" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

dependency_baseline_capture() {
  local pkg file state
  file="$(dependency_baseline_file)"
  mkdir -p "${BASE_DIR}" 2>/dev/null || return 1
  for pkg in "$@"; do
    [ -n "$pkg" ] || continue
    if grep -q "^${pkg}	" "$file" 2>/dev/null; then
      continue
    fi
    if dependency_pkg_present "$pkg"; then state=present; else state=absent; fi
    printf '%s\t%s\n' "$pkg" "$state" >>"$file" || return 1
  done
  return 0
}

dependency_baseline_state() {
  local pkg="$1" state
  state="$(awk -F '\t' -v p="$pkg" '$1 == p { print $2; exit }' "$(dependency_baseline_file)" 2>/dev/null)"
  [ -n "$state" ] || return 1
  printf '%s' "$state"
}

dependency_record() {
  local kind="$1" dep="$2" ref="$3" extra="${4:-}" file tmp
  [ -n "$kind" ] && [ -n "$dep" ] || return 1
  file="$(dependency_receipt_file)"
  mkdir -p "${BASE_DIR}" 2>/dev/null || return 1
  tmp="${file}.tmp.$$"
  {
    if [ -f "$file" ]; then
      awk -F '\t' -v k="$kind" -v d="$dep" '!($1 == k && $2 == d)' "$file"
    fi
    printf '%s\t%s\t%s\t%s\n' "$kind" "$dep" "$ref" "$extra"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$file" 2>/dev/null || true
  return 0
}

dependency_record_binary() {
  local dep="$1" path="$2" sum
  [ -n "$path" ] && [ -f "$path" ] || return 1
  sum="$(sha256_file "$path" 2>/dev/null)" || return 1
  [ -n "$sum" ] || return 1
  dependency_record binary "$dep" "$path" "$sum"
}

dependency_record_package() {
  local pkg="$1" pm state
  [ -n "$pkg" ] || return 1
  pm="$(dependency_pm 2>/dev/null)" || pm=unknown
  state="$(dependency_baseline_state "$pkg" 2>/dev/null)" || state=unknown
  dependency_record package "$pkg" "$pm" "$state"
}

# 回执存在且落盘哈希未变，才算“仍是我们装的那一份”。
dependency_binary_owned() {
  local dep="$1" path="$2" want cur
  want="$(awk -F '\t' -v d="$dep" -v p="$path" '$1 == "binary" && $2 == d && $3 == p { print $4; exit }' "$(dependency_receipt_file)" 2>/dev/null)"
  [ -n "$want" ] || return 1
  [ -f "$path" ] || return 1
  cur="$(sha256_file "$path" 2>/dev/null)" || return 1
  [ "$cur" = "$want" ]
}

dependency_binary_recorded() {
  local dep="$1" path="$2"
  awk -F '\t' -v d="$dep" -v p="$path" '$1 == "binary" && $2 == d && $3 == p { found = 1 } END { exit(found ? 0 : 1) }' "$(dependency_receipt_file)" 2>/dev/null
}

# 只删“有回执且哈希一致”的二进制；有回执但被替换则保留告警；
# 无回执（旧版安装）沿用字面量路径清理，保持向后兼容。
dependency_remove_binary() {
  local dep="$1" path="$2"
  [ -n "$path" ] || return 0
  if dependency_binary_owned "$dep" "$path"; then
    rm -f "$path" || return 1
    print_info "已回收由本管理器安装的 ${dep}：${path}"
    return 0
  fi
  if dependency_binary_recorded "$dep" "$path"; then
    print_warn "保留 ${path}：与安装回执哈希不一致（已被替换或升级），未删除。"
    return 0
  fi
  rm -f "$path" 2>/dev/null || return 1
  return 0
}

dependency_purge_packages() {
  local kind dep pm state pm_cmd
  local file
  file="$(dependency_receipt_file)"
  [ -f "$file" ] || return 0
  if [ "${DEPENDENCY_PURGE_PACKAGES:-0}" != 1 ]; then
    if grep -q '^package	' "$file" 2>/dev/null; then
      print_info "保留系统依赖包（本管理器安装的包会记入回执；如需一并卸载：DEPENDENCY_PURGE_PACKAGES=1）。"
    fi
    return 0
  fi
  while IFS='	' read -r kind dep pm state; do
    [ "$kind" = package ] || continue
    [ "$state" = absent ] || continue
    case "$pm" in
      apt) pm_cmd="apt-get remove -y" ;;
      apk) pm_cmd="apk del" ;;
      dnf) pm_cmd="dnf remove -y" ;;
      yum) pm_cmd="yum remove -y" ;;
      zypper) pm_cmd="zypper --non-interactive remove" ;;
      pacman) pm_cmd="pacman -R --noconfirm" ;;
      *) continue ;;
    esac
    if $pm_cmd "$dep" >/dev/null 2>&1; then
      print_info "已移除由本管理器安装的依赖包：${dep}"
    else
      print_warn "依赖包 ${dep} 移除失败，已跳过。"
    fi
  done <"$file"
  return 0
}

dependency_summary() {
  local file
  file="$(dependency_receipt_file)"
  if [ ! -f "$file" ] || [ ! -s "$file" ]; then
    print_info "依赖回执：无（本机尚未记录由管理器安装的二进制或包）。"
    return 0
  fi
  print_info "依赖回执（${file}）："
  awk -F '\t' '{ printf "  %-8s %-24s %-42s %s\n", $1, $2, $3, $4 }' "$file"
  return 0
}
