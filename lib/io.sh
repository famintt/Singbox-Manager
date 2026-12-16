#!/usr/bin/env bash
set -eEuo pipefail

umask 077

run_bounded() {
  # 默认 60s：慢机/高负载下 `sing-box check` 实测 9-12s 偶发超 30s，
  # 历史默认 30s 会把正常校验误判为超时并阻断启动/重载。上限仍为 120s。
  local seconds="${SBM_RUNTIME_TIMEOUT:-60}"
  [[ "$seconds" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$seconds" -le 120 ] || return 1
  command_exists timeout || return 1
  timeout -k 2 "$seconds" "$@"
}

download_budget_valid() {
  local budget="${SBM_DOWNLOAD_TIMEOUT:-300}" low_time="${SBM_DOWNLOAD_LOW_SPEED_TIME:-30}" low_limit="${SBM_DOWNLOAD_LOW_SPEED_LIMIT:-1024}"
  if ! [[ "$budget" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$budget" -gt 86400 ] ||
    ! [[ "$low_time" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$low_time" -gt 3600 ] ||
    ! [[ "$low_limit" =~ ^[1-9][0-9]{0,8}$ ]]; then
    print_err "下载预算/低速阈值无效。"; return 1
  fi
  command_exists timeout || { print_err "缺少 timeout，无法保证下载总时限。"; return 1; }
  command_exists curl || command_exists wget || { print_err "需要 curl 或 wget。"; return 1; }
}

# deadline is shared across tools, retries and every mirror in one operation.
download_file_until() {
  local url="$1" out="$2" deadline="$3" remaining tool
  for tool in curl wget; do
    command_exists "$tool" || continue
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || return 1
    if [ "$tool" = curl ]; then
      if timeout -k 2 "$remaining" curl -fsSL --retry 3 --retry-max-time "$remaining" \
        --connect-timeout 10 --max-time "$remaining" --speed-time "${SBM_DOWNLOAD_LOW_SPEED_TIME:-30}" \
        --speed-limit "${SBM_DOWNLOAD_LOW_SPEED_LIMIT:-1024}" "$url" -o "$out"; then return 0; fi
    elif timeout -k 2 "$remaining" wget -qO "$out" --tries=3 --timeout=30 "$url"; then return 0
    fi
  done
  return 1
}

download_file() {
  download_file_multi "$2" "$1"
}

# 原子替换文件：先写到目标目录内的临时文件，再 rename。
# 对正在运行的 /usr/local/bin/sbm 尤其重要——install 直接截断目标文件会让
# 当前 bash 进程后续读取到半截脚本（菜单/更新流程突然消失的典型根因）。
install_atomic() {
  local src="$1"
  local dst="$2"
  local mode="${3:-0755}"
  local tmp
  tmp="${dst}.tmp.$$"
  rm -f "${tmp}"
  if ! install -m "${mode}" "${src}" "${tmp}" 2>/dev/null; then
    rm -f "${tmp}"
    return 1
  fi
  if ! mv -f "${tmp}" "${dst}"; then
    rm -f "${tmp}"
    return 1
  fi
  return 0
}

download_file_multi() {
  local out="$1" tmp deadline url
  shift
  download_budget_valid || return 1
  deadline=$((SECONDS + ${SBM_DOWNLOAD_TIMEOUT:-300}))
  tmp="$(mktemp "${out}.download.XXXXXX")" || return 1
  for url in "$@"; do
    [ -n "${url}" ] || continue
    if download_file_until "$url" "$tmp" "$deadline"; then
      if ! mv -f -- "$tmp" "$out"; then rm -f -- "$tmp"; return 1; fi
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
  done
  rm -f -- "$tmp"
  print_err "下载失败或已耗尽整次操作预算（${SBM_DOWNLOAD_TIMEOUT:-300}s）。"
  return 1
}

sha256_file() {
  local target="$1"
  if command_exists sha256sum; then
    sha256sum "$target" | awk '{print $1}'
  elif command_exists shasum; then
    shasum -a 256 "$target" | awk '{print $1}'
  else
    openssl dgst -sha256 "$target" | awk '{print $2}'
  fi
}

sha256_matches() {
  local target="$1"
  local expected="$2"
  local actual
  [ -n "${expected}" ] || return 1
  actual="$(sha256_file "$target")"
  [ "${actual}" = "${expected}" ]
}

verify_sha256() {
  local target="$1"
  local expected="$2"
  local actual
  actual="$(sha256_file "$target")"
  if [ "$actual" != "$expected" ]; then
    fatal "SHA256 校验失败：${target}，预期 ${expected}，实际 ${actual}"
  fi
}

url_encode() {
  jq -nr --arg s "$1" '$s|@uri'
}

url_encode_many() {
  local jq_version jq_major jq_minor value

  jq_version="$(jq --version 2>/dev/null)" || return 1
  if [[ "${jq_version}" =~ ^jq-([0-9]+)\.([0-9]+) ]]; then
    jq_major="${BASH_REMATCH[1]}"
    jq_minor="${BASH_REMATCH[2]}"
  else
    for value in "$@"; do
      url_encode "$value" || return 1
    done
    return 0
  fi

  if (( 10#${jq_major} > 1 || (10#${jq_major} == 1 && 10#${jq_minor} >= 6) )); then
    jq -nr --args '$ARGS.positional[] | @uri' -- "$@"
  else
    for value in "$@"; do
      url_encode "$value" || return 1
    done
  fi
}

generate_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  elif command_exists uuidgen; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    local hex variant
    hex="$(openssl rand -hex 16)"
    variant="$(printf '%x' "$(((0x${hex:16:1} & 0x3) | 0x8))")"
    printf '%s-%s-%s-%s-%s\n' \
      "${hex:0:8}" \
      "${hex:8:4}" \
      "4${hex:13:3}" \
      "${variant}${hex:17:3}" \
      "${hex:20:12}"
  fi
}

generate_hex() {
  local bytes="${1:-8}"
  openssl rand -hex "$bytes"
}

random_ws_path() {
  printf '/%s' "$(generate_hex 4)"
}

generate_tag() {
  local prefix="$1"
  printf '%s-%s-%s' "$prefix" "$(date +%s)" "$(generate_hex 4)"
}

# 解析 GitHub 仓库最新 Release tag：依次尝试 curl 重定向、wget 响应头、git ls-remote，
# 三种工具任一可用即可；只读公开页面/协议，不调用 GitHub REST/GraphQL API。
# 用法：github_latest_release_tag <owner> <repo> <tag-regex>
github_latest_release_tag() {
  local owner="$1" repo="$2" pattern="$3"
  local page="https://github.com/${owner}/${repo}/releases/latest"
  local prefix="https://github.com/${owner}/${repo}/releases/tag/"
  local resolved tag

  if command_exists curl; then
    resolved="$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 \
      -o /dev/null -w '%{url_effective}' "$page" 2>/dev/null || true)"
    if [[ "$resolved" == "$prefix"* ]]; then
      tag="${resolved#"$prefix"}"
      if [[ "$tag" =~ ^(${pattern})$ ]]; then
        printf '%s\n' "$tag"
        return 0
      fi
    fi
  fi

  if command_exists wget; then
    resolved="$(wget -S --spider -T 20 "$page" 2>&1 || true)"
    tag="$(printf '%s\n' "$resolved" |
      sed -n 's/^[[:space:]]*[Ll]ocation:[[:space:]]*//p' | head -n 1 | tr -d '\r')"
    if [[ "$tag" == "$prefix"* ]]; then
      tag="${tag#"$prefix"}"
      if [[ "$tag" =~ ^(${pattern})$ ]]; then
        printf '%s\n' "$tag"
        return 0
      fi
    fi
  fi

  if command_exists git; then
    resolved="$(git ls-remote --tags --refs "https://github.com/${owner}/${repo}.git" 2>/dev/null || true)"
    tag="$(printf '%s\n' "$resolved" | sed -n 's@.*refs/tags/@@p' |
      grep -E "^(${pattern})$" | sort -V | tail -n 1 || true)"
    if [ -n "$tag" ]; then
      printf '%s\n' "$tag"
      return 0
    fi
  fi

  return 1
}
