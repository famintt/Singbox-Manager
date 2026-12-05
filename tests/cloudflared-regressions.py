#!/usr/bin/env python3
"""Isolated supply-chain failure fixtures; every candidate is a local shell stub."""
from pathlib import Path
import hashlib, json, os, signal, subprocess, tempfile, time
REPO = Path(__file__).resolve().parents[1]
SUITES = [
    {
        "base": r"""
source "$REPO/lib/io.sh"
source "$REPO/lib/install.sh"
print_err() { printf 'ERR %s\n' "$*" >&2; }
print_warn() { printf 'WARN %s\n' "$*" >&2; }
print_info() { :; }; print_ok() { :; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
detect_arch() { printf amd64; }
download_file_multi() { cp "$TMP/fixture" "$1"; }
install_atomic() { install -m 0755 "$1" "$2"; }
cloudflared_latest_tag() { printf 2026.12.1; }
cloudflared_cached_digest() { return 1; }
cloudflared_record_digest() { printf '%s\n' "$*" >"$TMP/cache"; }
CLOUDFLARED_VERSION=2026.12.0
CLOUDFLARED_CHANNEL=pin
declare -A CLOUDFLARED_SHA256=([amd64]="$DIGEST")
declare -A CLOUDFLARED_ASSET=([amd64]=cloudflared-linux-amd64)
CLOUDFLARED_BIN="$TMP/installed"
printf 'OLD\n' >"$CLOUDFLARED_BIN"
""",
        "cases": {
            'pin_valid': r"""
install_cloudflared_bin && grep -q 'cloudflared version' "$CLOUDFLARED_BIN"
""",
            'pin_mismatch_before_exec': r"""
CLOUDFLARED_SHA256[amd64]="$(printf '%064d' 0)"; if install_cloudflared_bin; then exit 1; fi; [ ! -e "$TMP/executed" ] && grep -qx OLD "$CLOUDFLARED_BIN"
""",
            'latest_cached_mismatch_before_exec': r"""
CLOUDFLARED_CHANNEL=latest; cloudflared_cached_digest() { printf '%064d' 0; }; if install_cloudflared_bin; then exit 1; fi; [ ! -e "$TMP/executed" ]
""",
            'pipe_empty_digest': r"""
CLOUDFLARED_CHANNEL=latest; CLOUDFLARED_ALLOW_TOFU=1; result="$(cloudflared_resolve_target amd64 asset)"; IFS='|' read -r v d m <<<"$result"; [ "$v" = 2026.12.1 ] && [ "$m" = tofu ]
""",
            'default_unknown_latest_uses_pin': r"""
CLOUDFLARED_CHANNEL=latest; unset CLOUDFLARED_ALLOW_TOFU; result="$(cloudflared_resolve_target amd64 asset)"; IFS='|' read -r v d m <<<"$result"; [ "$v" = 2026.12.0 ] && [ "$d" = "$DIGEST" ] && [ "$m" = pin ]
""",
            'default_tofu_rejected_before_exec': r"""
unset CLOUDFLARED_ALLOW_TOFU; sed -i 's/2026.12.0/2026.12.1/' "$TMP/fixture"; if install_cloudflared_candidate 2026.12.1 '' tofu cloudflared-linux-amd64; then exit 1; fi; [ ! -e "$TMP/executed" ]
""",
            'explicit_tofu_valid': r"""
CLOUDFLARED_CHANNEL=latest; CLOUDFLARED_ALLOW_TOFU=1; sed -i 's/2026.12.0/2026.12.1/' "$TMP/fixture"; install_cloudflared_bin && [ -s "$TMP/cache" ]
""",
            'disabled_tofu_falls_back_pin': r"""
CLOUDFLARED_CHANNEL=latest; CLOUDFLARED_ALLOW_TOFU=0; install_cloudflared_bin && grep -q 2026.12.0 "$CLOUDFLARED_BIN"
""",
            'unknown_channel_rejected': r"""
CLOUDFLARED_CHANNEL=typo; if install_cloudflared_bin; then exit 1; fi; [ ! -e "$TMP/executed" ]
""",
            'cache_failure_keeps_binary': r"""
CLOUDFLARED_CHANNEL=latest; CLOUDFLARED_ALLOW_TOFU=1; sed -i 's/2026.12.0/2026.12.1/' "$TMP/fixture"; cloudflared_record_digest() { return 1; }; if install_cloudflared_bin; then exit 1; fi; grep -qx OLD "$CLOUDFLARED_BIN"
""",
            'runtime_deadline': r"""
CLOUDFLARED_RUNTIME_TIMEOUT=1; printf '#!/bin/sh\nsleep 6\nprintf "cloudflared version 2026.12.0\\n"\n' >"$TMP/fixture"; DIGEST="$(sha256_file "$TMP/fixture")"; CLOUDFLARED_SHA256[amd64]="$DIGEST"; if install_cloudflared_bin; then exit 1; fi; grep -qx OLD "$CLOUDFLARED_BIN"
""",
        },
    },
    {
        "base": r"""
source "$REPO/lib/io.sh"
source "$REPO/lib/install.sh"
source "$REPO/lib/argo.sh"
print_err() { builtin printf 'ERR %s\n' "$*" >&2; }
print_warn() { builtin printf 'WARN %s\n' "$*" >&2; }
print_info() { :; }; print_ok() { :; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
detect_arch() { builtin printf amd64; }
download_file_multi() { cp "$TMP/fixture" "$1"; }
install_atomic() { install -m 0755 "$1" "$2"; }
cloudflared_latest_tag() { builtin printf 2026.12.1; }
cloudflared_cached_digest() { return 1; }
cloudflared_pin_cache_file() { builtin printf '%s/cache' "$TMP"; }
CLOUDFLARED_VERSION=2026.12.0
CLOUDFLARED_CHANNEL=latest
CLOUDFLARED_ALLOW_TOFU=1
declare -A CLOUDFLARED_SHA256=([amd64]="$DIGEST")
declare -A CLOUDFLARED_ASSET=([amd64]=cloudflared-linux-amd64)
CLOUDFLARED_BIN="$TMP/installed"
builtin printf 'OLD BINARY\n' >"$CLOUDFLARED_BIN"
builtin printf 'OLD CACHE\n' >"$TMP/cache"
""",
        "cases": {
            'actual_helper_write_failure_preserves_binary_and_cache': r"""
printf() { case "$1" in 'digest '*) return 42;; *) builtin printf "$@";; esac; }
if install_cloudflared_bin; then exit 1; fi
grep -qx 'OLD BINARY' "$CLOUDFLARED_BIN" && grep -qx 'OLD CACHE' "$TMP/cache"
""",
            'actual_helper_publish_failure_cleans_temporary': r"""
mktemp() { local x; x="$(command mktemp "$@")" || return 1; builtin printf '%s' "$x" >"$TMP/cache-temp"; builtin printf '%s' "$x"; }
mv() { return 42; }
if cloudflared_record_digest 2026.12.1 amd64 "$DIGEST"; then exit 1; fi
[ ! -e "$(cat "$TMP/cache-temp")" ] && grep -qx 'OLD CACHE' "$TMP/cache"
""",
        },
    },
]
results = []
for index, suite in enumerate(SUITES):
    for name, body in suite["cases"].items():
        with tempfile.TemporaryDirectory(prefix="sbm-cloudflared-") as folder:
            temp = Path(folder)
            version = "2026.12.0" if index == 0 else "2026.12.1"
            data = ('#!/bin/sh\nprintf executed >>"$TMP/executed"\nprintf "cloudflared version ' + version + ' (fixture)\\n"\n').encode()
            fixture = temp / "fixture"
            fixture.write_bytes(data)
            fixture.chmod(0o755)
            env = os.environ.copy()
            env.update(REPO=str(REPO), TMP=folder, DIGEST=hashlib.sha256(data).hexdigest())
            start = time.monotonic()
            process = subprocess.Popen(["bash", "-c", suite["base"] + "\n" + body], env=env,
                                       text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            try:
                output, _ = process.communicate(timeout=4)
                status = process.returncode
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                output, _ = process.communicate()
                status = 124
            if status:
                print(output, flush=True)
            result = {"case": name, "passed": status == 0, "status": status,
                      "seconds": round(time.monotonic() - start, 3)}
            results.append(result)
            print(json.dumps(result), flush=True)
assert all(result["passed"] for result in results)
print(f"cloudflared-regressions: {len(results)} passed")
