#!/usr/bin/env bash
# Real sing-box 1.14.0 schema + local DNS acceptance. Supply an already verified
# binary explicitly; this test never downloads cores or touches installed state.
# Usage: SINGBOX_BIN=/verified/path/sing-box bash tests/accept-1.14.0.sh
set -eEuo pipefail
umask 077
SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${SINGBOX_BIN:-}" ] || [ ! -x "$SINGBOX_BIN" ]; then
  printf 'SINGBOX_BIN must name an already verified executable 1.14.0 core.\n' >&2
  exit 2
fi
SINGBOX_BIN="$(cd -- "$(dirname -- "$SINGBOX_BIN")" && pwd)/$(basename -- "$SINGBOX_BIN")"
_version="$("$SINGBOX_BIN" version 2>/dev/null | sed -n '1s/^sing-box version //p')" || exit 2
if [ "$_version" != 1.14.0 ]; then
  printf 'Expected exactly sing-box 1.14.0, got: %s\n' "${_version:-unknown}" >&2
  exit 2
fi
for tool in jq openssl python3; do
  command -v "$tool" >/dev/null || { printf 'Missing test dependency: %s\n' "$tool" >&2; exit 2; }
done
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/sbm-accept-1.14.0.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export SOURCE_ROOT SINGBOX_BIN BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib"
export CERT_DIR="$TEST_ROOT/state/certs" LOG_DIR="$TEST_ROOT/state/logs" RUNTIME_DIR="$TEST_ROOT/state/runtime"
export NODES_FILE="$TEST_ROOT/state/nodes.json" SECRETS_FILE="$TEST_ROOT/state/secrets.json"
export CONFIG_FILE="$TEST_ROOT/state/config.json" SETTING_FILE="$TEST_ROOT/state/settings.json" LOCK_FILE="$TEST_ROOT/state/.lock"
export CLOUDFLARED_BIN="$TEST_ROOT/no-cloudflared"
for path in "$BASE_DIR" "$LIB_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$LOCK_FILE"; do
  [[ "$path" == "$TEST_ROOT/"* ]] || exit 2
done
# Use the repository module loader, including fmt/network/render dependencies.
# shellcheck source=/dev/null
. "$SOURCE_ROOT/lib/env.sh"
sbm_load_all
while IFS= read -r _key; do unset -v "$_key"; done < <(settings_persisted_keys)
init_storage
for fn in node_meta_array render_config is_ip_address system_has_port port_owner_name pick_free_clash_port; do
  declare -F "$fn" >/dev/null || { printf 'Missing dependency: %s\n' "$fn" >&2; exit 1; }
done

# Fresh, non-production key/certificate material and metadata exercise every
# renderer protocol branch, including both legacy XUDP and Snell versions.
_generate_self_signed "$CERT_DIR/fixture.key" "$CERT_DIR/fixture.crt" node.example
_pair="$("$SINGBOX_BIN" generate reality-keypair)"
_private="$(printf '%s\n' "$_pair" | sed -n 's/^PrivateKey: //p')"
_public="$(printf '%s\n' "$_pair" | sed -n 's/^PublicKey: //p')"
[ -n "$_private" ] && [ -n "$_public" ] || exit 1
jq -n --arg cert "$CERT_DIR/fixture.crt" --arg key "$CERT_DIR/fixture.key" --arg pub "$_public" '
  def node($protocol; $port): {protocol:$protocol,name:$protocol,port:$port,
    tls_server:"node.example",reality_server:"www.example.com",public_key:$pub,short_id:"abcd,1234",
    ws_path:"/fixture",certificate_mode:"self-signed",certificate_path:$cert,key_path:$key};
  {reality:node("vless-reality";31001),ws:node("vless-ws-tls";31002),anytls:node("anytls";31003),
   snell5:(node("snell";31004)+{snell_version:5}),snell6:(node("snell";31005)+{snell_version:6}),
   xudp_reality:node("vless-xudp";31006),xudp_tls:(node("vless-xudp";31007)|.reality_server=""),
   argo:node("vless-argo";31008),tuic:node("tuic-v5";31009),hy2:node("hy2";31010),
   socks:(node("socks5";31011)+{username:"fixture-user"})}' >"$NODES_FILE"
jq -n --arg private "$_private" --slurpfile nodes "$NODES_FILE" '
  $nodes[0] | with_entries(.value={uuid:"00000000-0000-4000-8000-000000000001",password:"fixture-password",private_key:$private})
  | .xudp_tls.private_key=""' >"$SECRETS_FILE"
ip_version=6 bbr_profile=conservative render_config
"$SINGBOX_BIN" check -c "$CONFIG_FILE"
jq -e '
  (.inbounds|length)==11 and (.route|has("sniff")|not) and
  .dns.strategy == "prefer_ipv6" and .route.default_domain_resolver.server == .dns.servers[0].tag and
  all(.inbounds[]; (has("tcp_keep_alive_interval")|not) and (if has("tcp_keep_alive") then .tcp_keep_alive|type=="string" else true end)) and
  ([.inbounds[]|select(.type=="snell")|.version]|sort)==[5,6] and
  ([.inbounds[]|select(.tag=="hy2")][0].bbr_profile)=="conservative" and
  ([.inbounds[]|select(.tag=="tuic")][0].zero_rtt_handshake == true) and
  .experimental.clash_api.external_controller != null and
  all(.dns.servers[]; has("type") and (has("address")|not))' "$CONFIG_FILE" >/dev/null
printf 'PASS: 11 fresh protocol fixtures render and pass real 1.14.0 check.\n'

# Real-core DNS schema acceptance for every supported transport. Host, explicit
# port and path remain separate; unsupported query and escaped slash URLs fail.
_dns_urls=(
  'https://doh.example:8443/custom-query/a%20b'
  'https://[::1]:9443/custom-query/v6'
  'h3://[2001:db8::1]:9443/other-query'
  'tls://[::1]:8853'
  'quic://[::1]:8854'
  'udp://1.1.1.1:5353'
  'tcp://[::1]:5354'
)
for _url in "${_dns_urls[@]}"; do
  _dns="$(dns_servers="$_url" render_dns_object)"
  jq -n --argjson dns "$_dns" '$dns + {outbounds:[{type:"direct",tag:"direct"}],route:{final:"direct",default_domain_resolver:{server:$dns.dns.final}}}' >"$TEST_ROOT/dns-check.json"
  "$SINGBOX_BIN" check -c "$TEST_ROOT/dns-check.json"
done
printf 'PASS: 7 DNS transport URL fixtures pass real 1.14.0 check.\n'

# Real DNS messages traverse core UDP hijack -> rendered HTTPS transport -> local
# trusted TLS server. Inspect the received request URI and the actual A response.
# Servers are loopback-only, use ephemeral ports, and never query public resolvers.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -keyout "$TEST_ROOT/dns.key" -out "$TEST_ROOT/dns.crt" -subj '/CN=fixture' \
  -addext 'subjectAltName=IP:127.0.0.1,IP:::1' >/dev/null 2>&1
cat >"$TEST_ROOT/dns-query.py" <<'PY'
import http.server
import json
import pathlib
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time

root, repo, binary = map(pathlib.Path, sys.argv[1:])
uri = '/custom-query/a%20b'
wire = struct.pack('!HHHHHH', 0x1234, 0x0100, 1, 0, 0, 0) + b'\x05probe\x07fixture\x07invalid\x00' + struct.pack('!HH', 1, 1)
answer_ip = socket.inet_aton('203.0.113.42')
for family, host in [(socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')]:
    seen = []
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            query = self.rfile.read(int(self.headers['Content-Length']))
            seen.append(self.path)
            if self.path != uri:
                self.send_error(404)
                return
            response = query[:2] + struct.pack('!HHHHH', 0x8180, 1, 1, 0, 0) + query[12:] + b'\xc0\x0c' + struct.pack('!HHIH', 1, 1, 30, 4) + answer_ip
            self.send_response(200)
            self.send_header('Content-Type', 'application/dns-message')
            self.send_header('Content-Length', str(len(response)))
            self.end_headers()
            self.wfile.write(response)
        def log_message(self, *_):
            pass
    class Server(http.server.ThreadingHTTPServer):
        address_family = family
    server = Server((host, 0), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(root / 'dns.crt', root / 'dns.key')
    context.set_alpn_protocols(['http/1.1'])
    server.socket = context.wrap_socket(server.socket, server_side=True)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    bracketed = f'[{host}]' if family == socket.AF_INET6 else host
    url = f'https://{bracketed}:{server.server_port}{uri}'
    rendered = subprocess.check_output(['bash', '-c', 'source "$1/lib/settings.sh"; settings_dns_servers_json "$2"', 'fixture', str(repo), url], text=True)
    dns = json.loads(rendered)[0]
    dns.update(tag='fixture', tls={'enabled': True, 'certificate_path': str(root / 'dns.crt')})
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reserved:
        reserved.bind(('127.0.0.1', 0))
        port = reserved.getsockname()[1]
    config = {
        'log': {'level': 'warn'},
        'dns': {'servers': [dns], 'final': 'fixture', 'disable_cache': True},
        'inbounds': [{'type': 'direct', 'tag': 'dns-in', 'listen': '127.0.0.1', 'listen_port': port, 'network': 'udp'}],
        'outbounds': [{'type': 'direct', 'tag': 'direct'}],
        'route': {'rules': [{'inbound': ['dns-in'], 'action': 'hijack-dns'}], 'final': 'direct', 'default_domain_resolver': {'server': 'fixture'}},
    }
    config_path = root / ('query-v6.json' if family == socket.AF_INET6 else 'query-v4.json')
    config_path.write_text(json.dumps(config))
    process = None
    try:
        subprocess.run([str(binary), 'check', '-c', str(config_path)], check=True)
        with (root / 'query.log').open('w+') as log:
            process = subprocess.Popen([str(binary), 'run', '-c', str(config_path)], stdout=log, stderr=log)
            received = None
            deadline = time.monotonic() + 8
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
                client.settimeout(0.35)
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        break
                    client.sendto(wire, ('127.0.0.1', port))
                    try:
                        received, _ = client.recvfrom(4096)
                        break
                    except TimeoutError:
                        continue
            if not received or not received.endswith(answer_ip) or not seen or any(path != uri for path in seen):
                log.seek(0)
                raise AssertionError(f'DNS request/answer failed for {host}; received={received!r}; requests={seen}; core={log.read()[:4000]}')
            print(f'PASS: real DNS A query via HTTPS {host}, explicit port and encoded path retained.')
    finally:
        if process and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=3)
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)
PY
python3 "$TEST_ROOT/dns-query.py" "$TEST_ROOT" "$SOURCE_ROOT" "$SINGBOX_BIN"

cp "$CONFIG_FILE" "$TEST_ROOT/before-invalid.json"
if dns_servers='https://good/invalid#fragment' render_config >/dev/null 2>&1; then
  printf 'Invalid DNS unexpectedly rendered successfully.\n' >&2
  exit 1
fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/before-invalid.json"
printf 'PASS: invalid URL rejects render and preserves the validated configuration.\n'
printf 'PASS: isolated 1.14.0 schema + local DNS acceptance complete.\n'
