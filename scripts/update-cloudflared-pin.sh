#!/usr/bin/env bash
# 更新 metadata/upstream.env 中固定的 cloudflared 版本与各架构 SHA256。
#
# 用法：
#   bash scripts/update-cloudflared-pin.sh              # 解析官方最新 tag 并更新
#   bash scripts/update-cloudflared-pin.sh 2026.12.0    # 指定版本
#   bash scripts/update-cloudflared-pin.sh --check      # 只检查是否落后，落后返回 1
#
# 说明：
#   - 通过 git ls-remote 解析版本，不调用 GitHub REST/GraphQL API；
#   - 资产走 releases/download 直链，下载后本地计算 SHA256，作为新的可信摘要；
#   - 只改 metadata/upstream.env，不碰其他文件；改完必须跑 tests/smoke.sh 再发版。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ROOT_DIR}/metadata/upstream.env"
REPO_URL="https://github.com/cloudflare/cloudflared"

declare -A ASSET=(
  [amd64]="cloudflared-linux-amd64"
  [arm64]="cloudflared-linux-arm64"
  [armv7]="cloudflared-linux-armhf"
  [armv6]="cloudflared-linux-arm"
)
ORDER=(amd64 arm64 armv7 armv6)

die() { printf '[错误] %s\n' "$*" >&2; exit 1; }
info() { printf '[信息] %s\n' "$*"; }

latest_version() {
  git ls-remote --tags --refs "${REPO_URL}" 2>/dev/null |
    sed -n 's#.*refs/tags/##p' |
    grep -E '^[0-9]{4}\.[0-9]+\.[0-9]+$' |
    sort -V |
    tail -n 1
}

pinned_version() {
  {
    sed -n 's/^CLOUDFLARED_VERSION="\${CLOUDFLARED_VERSION:-\([0-9.]*\)}"/\1/p' "${ENV_FILE}"
    sed -n 's/^CLOUDFLARED_VERSION="\([0-9][0-9.]*\)"/\1/p' "${ENV_FILE}"
  } | head -n 1
}

[ -f "${ENV_FILE}" ] || die "找不到 ${ENV_FILE}"
[ "$(uname -s)" = "Linux" ] || info "非 Linux 环境：仅下载与计算摘要，不会执行任何二进制"

latest="$(latest_version || true)"
pinned="$(pinned_version || true)"
[ -n "${pinned}" ] || die "无法从 ${ENV_FILE} 读取当前固定版本"

if [ "${1:-}" = "--check" ]; then
  [ -n "${latest}" ] || die "无法解析官方最新版本（网络或 git 不可用）"
  info "当前固定：${pinned}"
  info "官方最新：${latest}"
  if [ "${latest}" = "${pinned}" ]; then
    info "已是最新，无需更新"
    exit 0
  fi
  printf '[提醒] cloudflared 固定版本落后 %s，请执行：bash scripts/update-cloudflared-pin.sh\n' "${latest}" >&2
  exit 1
fi

target="${1:-${latest}}"
[ -n "${target}" ] || die "无法解析官方最新版本（网络或 git 不可用）"
[[ "${target}" =~ ^[0-9]{4}\.[0-9]+\.[0-9]+$ ]] || die "版本号格式非法：${target}"

info "目标版本：${target}（当前固定：${pinned}）"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

declare -A digest=()
for arch in "${ORDER[@]}"; do
  name="${ASSET[$arch]}"
  file="${tmpdir}/${name}"
  url="${REPO_URL}/releases/download/${target}/${name}"
  info "下载 ${name}"
  curl -fsSL --retry 3 --connect-timeout 15 -o "${file}" "${url}" ||
    die "下载失败：${url}"
  size="$(wc -c <"${file}")"
  [ "${size}" -gt 1000000 ] || die "${name} 体积异常（${size} 字节），拒绝使用"
  digest[$arch]="$(sha256sum "${file}" | awk '{print $1}')"
  info "  ${arch} ${digest[$arch]}"
done

PY=""
if command -v python3 >/dev/null 2>&1 && python3 -c pass >/dev/null 2>&1; then
  PY=python3
elif command -v python >/dev/null 2>&1 && python -c pass >/dev/null 2>&1; then
  PY=python
fi
[ -n "${PY}" ] || die "需要 python3 或 python 来改写 metadata/upstream.env"

"${PY}" - "${ENV_FILE}" "${target}" \
  "${digest[amd64]}" "${digest[arm64]}" "${digest[armv7]}" "${digest[armv6]}" <<'PYEOF'
import re
import sys

path, version, *digests = sys.argv[1:7]
archs = ["amd64", "arm64", "armv7", "armv6"]
assert len(digests) == 4, "需要四个架构的摘要"
text = open(path, encoding="utf-8").read()

text, n1 = re.subn(r'^CLOUDFLARED_VERSION=.*$',
                   'CLOUDFLARED_VERSION="${CLOUDFLARED_VERSION:-%s}"' % version,
                   text, count=1, flags=re.M)
text, n2 = re.subn(r'^CLOUDFLARED_FALLBACK_VERSION="[0-9.]+"$',
                   'CLOUDFLARED_FALLBACK_VERSION="%s"' % version, text, count=1, flags=re.M)
if not n1:
    raise SystemExit("无法定位 CLOUDFLARED_VERSION 行，请手工检查 metadata/upstream.env")

marker = "declare -A CLOUDFLARED_SHA256=("
head, sep, tail = text.partition(marker)
if not sep:
    raise SystemExit("找不到 CLOUDFLARED_SHA256 区块")
body, sep2, rest = tail.partition(")")
for arch, digest in zip(archs, digests):
    body, n = re.subn(r'(\[%s\]=")[0-9a-f]{64}(")' % arch,
                      r'\g<1>%s\g<2>' % digest, body, count=1)
    if not n:
        raise SystemExit("无法定位 %s 的摘要行" % arch)
text = head + sep + body + sep2 + rest
open(path, "w", encoding="utf-8", newline="\n").write(text)
print("已写入 %s" % path)
PYEOF

info "完成。后续步骤："
printf '  1) bash tests/smoke.sh\n  2) git diff metadata/upstream.env\n  3) 提升补丁版本并发版\n'
