#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d)"
trap 'rm -rf -- "$TEMP"' EXIT
export BASE_DIR="$TEMP/state" LIB_DIR="$TEMP/lib" CLOUDFLARED_BIN="$TEMP/cloudflared" SBM_TEST_MODE=1
source "$ROOT/sb.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
init_storage
printf old >"$TEMP/original"
acquire_lock() { printf lock >>"$TEMP/events"; }
release_lock() { printf release >>"$TEMP/events"; }
auto_has_node_env() { return 0; }
auto_collect_specs() { printf 'vless-argo 18080\n'; }
auto_argo_requested() { return 0; }
ensure_singbox_ready() { touch "$TEMP/core-touched"; }
backup_state() { touch "$TEMP/snapshot-touched"; return 1; }
install_cloudflared_bin() { printf download >>"$TEMP/events"; return 1; }
if auto_install ins; then fail failed_download_accepted; fi
[ ! -e "$TEMP/core-touched" ] && [ ! -e "$TEMP/snapshot-touched" ] || fail late_dependency
[ "$(cat "$TEMP/events")" = lockdownloadrelease ] || fail lock_cleanup
install_cloudflared_bin() { printf '#!/bin/sh\nexit 0\n' >"$CLOUDFLARED_BIN"; chmod 0755 "$CLOUDFLARED_BIN"; }
ensure_argo_dependency || fail install
install_cloudflared_bin() { fail unnecessary_reinstall; }
ensure_argo_dependency || fail installed_dependency
printf 'dependency-regressions: first-use Argo failure precedes core/snapshot mutations, lock released, existing binary retained\n'
# An idle dependency can belong to a stopped sibling manager; never infer ownership from /proc.
argo_required() { return 1; }
previous="$(sha256_file "$CLOUDFLARED_BIN")"
cleanup_unused_cloudflared
[ "$previous" = "$(sha256_file "$CLOUDFLARED_BIN")" ] || fail idle_shared_dependency_removed
printf 'dependency-regressions: shared cloudflared retained with no local Argo or running tunnel\n'
(
  systemd_available() { return 1; }
  openrc_available() { return 1; }
  command_exists() { [ "$1" != "${missing_tool:-none}" ]; }
  apk() { [ "$*" = 'info -e gcompat' ] && [ -e "$TEMP/gcompat" ]; }
  pkg_install() { printf '%s\n' "$*" >>"$TEMP/installed"; [ "$*" = gcompat ] && touch "$TEMP/gcompat"; }
  if verify_runtime_prereqs 2>/dev/null; then fail alpine_missing_gcompat; fi
  ensure_dependencies || fail alpine_runtime_install
  ensure_dependencies || fail alpine_already_provisioned
  [ "$(cat "$TEMP/installed")" = gcompat ] || fail alpine_duplicate_install
  if missing_tool=setpriv deps_present; then fail missing_setpriv; fi

  # BusyBox setpriv 同名存在但不认 --reuid 等参数：能力探测必须拒绝，
  # ensure_dependencies 应触发 util-linux 安装，安装后探测恢复通过。
  mkdir -p "$TEMP/util-bin" "$TEMP/busybox-bin"
  cat >"$TEMP/busybox-bin/setpriv" <<'BUSYBOX_SETPRIV'
#!/bin/sh
echo "setpriv: unrecognized option: reuid=singbox-manager" >&2
exit 1
BUSYBOX_SETPRIV
  chmod 0755 "$TEMP/busybox-bin/setpriv"
  (
    unset missing_tool
    PATH="$TEMP/util-bin:$TEMP/busybox-bin:$PATH"
    export PATH
    hash -r
    pkg_install() {
      printf '%s\n' "$*" >>"$TEMP/busybox-installed"
      case " $* " in
        *" util-linux "*)
          printf '#!/usr/bin/env bash\nshift 6\nexec "$@"\n' >"$TEMP/util-bin/setpriv"
          chmod 0755 "$TEMP/util-bin/setpriv"
          ;;
      esac
    }
    if deps_present; then fail busybox_setpriv_accepted; fi
    if (verify_runtime_prereqs 2>/dev/null); then fail busybox_setpriv_verify_accepted; fi
    ensure_dependencies || fail busybox_setpriv_not_provisioned
    grep -qw util-linux "$TEMP/busybox-installed" || fail busybox_setpriv_no_util_linux
    deps_present || fail busybox_setpriv_still_rejected
    (verify_runtime_prereqs) || fail busybox_setpriv_verify_failed
  )
)
printf 'dependency-regressions: Alpine compatibility runtime, non-systemd setpriv and BusyBox setpriv capability probe checked\n'
