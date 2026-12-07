#!/usr/bin/env bash
# Loopback-only acceptance of an already downloaded pinned static Otter core.
# Usage: OTTER_BIN=/verified/otter-server bash tests/otter-live.sh
set -eEuo pipefail
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
: "${OTTER_BIN:?Set OTTER_BIN to the verified static Otter v0.2.7 binary}"
TEMP="$(mktemp -d)"; CHILD=''
cleanup() {
  if [ -n "$CHILD" ]; then kill "$CHILD" 2>/dev/null || true; wait "$CHILD" 2>/dev/null || true; fi
  rm -rf -- "$TEMP"
}
trap cleanup EXIT
BASE_DIR="$TEMP/state"
source "$ROOT/lib/env.sh"
source "$ROOT/lib/otter.sh"
[ "$("$OTTER_BIN" --version)" = 'otter-server 0.2.7' ]
[ "$(sha256sum "$OTTER_BIN" | awk '{print $1}')" = "$(otter_static_sha256)" ]
mkdir -p "$BASE_DIR"
otter_generate_cert "$BASE_DIR" www.apple.com
for profile in default high; do
  for quic in 0 1; do
    port="$(python3 - <<'PY'
import socket
with socket.socket() as tcp, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
    tcp.bind(('127.0.0.1', 0))
    port = tcp.getsockname()[1]
    udp.bind(('127.0.0.1', port))
    print(port)
PY
)"
    otter_write_server_toml "$BASE_DIR" "$port" token "$quic" "$profile"
    otter_write_invitation "$BASE_DIR" "127.0.0.1:$port" www.apple.com token "$quic" 'HK 中文 #100%'
    otter_link_from_invitation "$BASE_DIR" www.apple.com >"$TEMP/manager-link"
    "$OTTER_BIN" link --invitation "$BASE_DIR/invitation.json" >"$TEMP/upstream-link"
    python3 - "$TEMP" <<'PY'
import base64, json, pathlib, sys, urllib.parse
root = pathlib.Path(sys.argv[1])
for filename in ('manager-link', 'upstream-link'):
    link = next(line for line in (root / filename).read_text().splitlines() if line.startswith('otter://'))
    payload, fragment = link[8:].split('#', 1)
    invitation = json.loads(base64.urlsafe_b64decode(payload + '=' * (-len(payload) % 4)))
    assert invitation['name'] == 'HK 中文 #100%'
    assert invitation['server_name'] == 'www.apple.com'
    assert urllib.parse.unquote(fragment) == invitation['name']
PY
    "$OTTER_BIN" run --config "$BASE_DIR/server.toml" >"$TEMP/server.log" 2>&1 &
    CHILD=$!
    python3 - "$port" "$quic" <<'PY'
import errno, socket, sys, time
port, quic = map(int, sys.argv[1:])
for attempt in range(100):
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=0.1):
            pass
        break
    except OSError:
        if attempt == 99: raise
        time.sleep(0.02)
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
    try:
        udp.bind(('127.0.0.1', port))
    except OSError as error:
        assert quic and error.errno == errno.EADDRINUSE, error
    else:
        assert not quic, 'QUIC socket missing'
PY
    kill -0 "$CHILD"
    kill "$CHILD"; wait "$CHILD" || true; CHILD=''
    printf 'PASS Otter 0.2.7: profile=%s quic=%s real config, invitation, TCP/UDP listeners\n' "$profile" "$quic"
  done
done
