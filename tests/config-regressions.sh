#!/usr/bin/env bash
# Offline regressions. All state, certificates, and deliberately fake version
# binaries live in one private directory; no installed files or services are used.
set -eEuo pipefail
umask 077

SOURCE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/sbm-config.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export SOURCE_ROOT BASE_DIR="$TEST_ROOT/state" LIB_DIR="$TEST_ROOT/lib"
export CERT_DIR="$TEST_ROOT/state/certs" LOG_DIR="$TEST_ROOT/state/logs" RUNTIME_DIR="$TEST_ROOT/state/runtime"
export NODES_FILE="$TEST_ROOT/state/nodes.json" SECRETS_FILE="$TEST_ROOT/state/secrets.json"
export CONFIG_FILE="$TEST_ROOT/state/config.json" SETTING_FILE="$TEST_ROOT/state/settings.json" LOCK_FILE="$TEST_ROOT/state/.lock"
export SINGBOX_BIN="$TEST_ROOT/no-real-core" CLOUDFLARED_BIN="$TEST_ROOT/no-cloudflared"
for path in "$BASE_DIR" "$LIB_DIR" "$CERT_DIR" "$LOG_DIR" "$RUNTIME_DIR" "$NODES_FILE" "$SECRETS_FILE" "$CONFIG_FILE" "$SETTING_FILE" "$LOCK_FILE"; do
  [[ "$path" == "$TEST_ROOT/"* ]] || exit 2
done
# shellcheck source=/dev/null
. "$SOURCE_ROOT/lib/env.sh"
sbm_load_all
init_storage
unset -v dns_servers bbr_profile
clash_api=0
export clash_api
passes=0
pass() { passes=$((passes + 1)); printf 'ok %s - %s\n' "$passes" "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
json_is() { printf '%s' "$1" | jq -e "$2" >/dev/null || fail "$3"; pass "$3"; }

json_is "$(dns_servers='https://doh.example:8443/custom-query/a%20b,h3://[2001:db8::1]:9443/other' render_dns_object)" \
  '.dns.servers[0] == {tag:"primary",type:"https",server:"doh.example",server_port:8443,path:"/custom-query/a%20b",domain_resolver:"bootstrap"} and .dns.servers[1] == {type:"h3",server:"2001:db8::1",server_port:9443,path:"/other"}' 'path, port, and IPv6 remain distinct fields'
json_is "$(dns_servers='udp://1.1.1.1:5353,tcp://[::1]:5354,tls://dns.example:8853,quic://[::1]:8854' render_dns_object)" \
  '[.dns.servers[0:4][] | .type] == ["udp","tcp","tls","quic"] and .dns.servers[1].server == "::1" and .dns.servers[2].server_port == 8853' 'all supported non-HTTP transports parse'
json_is "$(dns_servers='https://doh.example' render_dns_object)" '.dns.servers[0].path == "/dns-query"' 'absent path uses explicit wire-format endpoint'
json_is "$(render_dns_object)" '.dns.servers[1].path == "/dns-query" and (.dns.servers|length)==3' 'default wire-format DNS endpoint is explicit'
for bad in 'http://plain' 'https://' 'https://good,,https://bad' ',https://good' 'https://good,' \
  'https://user:pass@good/query' 'https://good/query#fragment' 'https://good:0/query' 'https://good:65536/query' \
  'https://good:abc/query' 'https://[::1/query' 'https://::1/query' 'https://[:::1]/query' 'https://[12345::1]/query' \
  'https://256.1.1.1/query' 'https://bad_name/query' 'https://bad..name/query' 'https://good/a%ZZ' \
  'tls://good/path' 'udp://1.1.1.1?x=y' ' https://good/query' $'https://good/quer\ny' \
  'https://good/query?key=x' 'https://good?key=x' 'https://good/a%2Fb' 'h3://good/path?key=x'; do
  if dns_servers="$bad" render_dns_object >"$TEST_ROOT/rejected.json" 2>"$TEST_ROOT/rejected.err"; then
    fail "invalid DNS URL was accepted"
  fi
  [ ! -s "$TEST_ROOT/rejected.json" ] || fail 'rejected DNS rendered fallback data'
done
pass '26 malformed or unsupported URL cases fail without default/off output'

# A successful render must retain these settings across a subsequent shell command.
_generate_self_signed "$CERT_DIR/test.key" "$CERT_DIR/test.crt" 'node.example'
jq -n --arg cert "$CERT_DIR/test.crt" --arg key "$CERT_DIR/test.key" \
  '{test:{protocol:"hy2",name:"fixture",port:28443,certificate_mode:"self-signed",certificate_path:$cert,key_path:$key}}' >"$NODES_FILE"
printf '%s\n' '{"test":{"password":"fixture-password"}}' >"$SECRETS_FILE"
dns_servers='https://doh.example:8443/custom-query/a%20b' bbr_profile=conservative render_config
jq -S '{dns,inbounds}' "$CONFIG_FILE" >"$TEST_ROOT/first.json"
render_config
jq -S '{dns,inbounds}' "$CONFIG_FILE" >"$TEST_ROOT/second.json"
cmp -s "$TEST_ROOT/first.json" "$TEST_ROOT/second.json" || fail 'DNS or HY2 BBR changed on second render'
json_is "$(cat "$CONFIG_FILE")" '.inbounds[0].bbr_profile == "conservative" and .dns.servers[0].path == "/custom-query/a%20b"' 'DNS and HY2 BBR persist across commands'
json_is "$(cat "$CONFIG_FILE")" '.route.default_domain_resolver.server == .dns.servers[0].tag and .dns.final == "primary" and .dns.servers[0].domain_resolver == "bootstrap"' 'the selected DNS server handles normal resolution'
dns_servers=off render_config
render_config
json_is "$(cat "$CONFIG_FILE")" 'has("dns")|not' 'explicit DNS off remains off on the next render'
json_is "$(dns_servers='https://override.example/path' render_dns_object)" '.dns.servers[0].server == "override.example"' 'nonempty environment overrides persisted off'
json_is "$(dns_servers='' render_dns_object)" 'has("dns")|not' 'empty environment preserves stored setting'

cp "$CONFIG_FILE" "$TEST_ROOT/valid-config"
cp "$SETTING_FILE" "$TEST_ROOT/valid-settings"
if dns_servers='https://good/bad#fragment' render_config >/dev/null 2>&1; then fail 'invalid URL render succeeded'; fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/valid-config" || fail 'invalid URL replaced valid configuration'
cmp -s "$SETTING_FILE" "$TEST_ROOT/valid-settings" || fail 'invalid URL changed settings'
if bbr_profile=invalid render_config >/dev/null 2>&1; then fail 'invalid BBR render succeeded'; fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/valid-config" || fail 'invalid BBR replaced valid configuration'
if dns_servers='https://good/path' bbr_profile=invalid settings_persist_environment >/dev/null 2>&1; then fail 'partial settings update succeeded'; fi
cmp -s "$SETTING_FILE" "$TEST_ROOT/valid-settings" || fail 'invalid multi-setting patch partially committed'
if dns_servers=$'https://good/path\n' render_config >/dev/null 2>&1; then fail 'trailing newline endpoint was repaired'; fi
cmp -s "$SETTING_FILE" "$TEST_ROOT/valid-settings" || fail 'invalid newline URL changed settings'
jq --arg value $'https://good/path\n' '.dns_servers=$value' "$SETTING_FILE" >"$TEST_ROOT/invalid-settings"
cp "$TEST_ROOT/invalid-settings" "$SETTING_FILE"
if render_config >/dev/null 2>&1; then fail 'persisted trailing newline endpoint was repaired'; fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/valid-config" || fail 'invalid persisted URL replaced valid configuration'
cp "$TEST_ROOT/valid-settings" "$SETTING_FILE"
pass 'invalid DNS and BBR fail closed and preserve config/settings'
keys="$(settings_persisted_keys)"
[ "$(printf '%s\n' "$keys" | sort -u | wc -l)" = "$(printf '%s\n' "$keys" | wc -l)" ] || fail 'duplicate schema key'
[[ $'\n'"$keys"$'\n' == *$'\ndns_servers\n'* && $'\n'"$keys"$'\n' == *$'\nbbr_profile\n'* ]] || fail 'schema lacks persistent DNS/BBR'
for _key in sub_machine_id sub_allow_http_loopback sub_shared_write sub_debug_raw sub_debug_retention_hours; do
  [[ $'\n'"$keys"$'\n' == *$'\n'"$_key"$'\n'* ]] || fail "schema lacks $_key"
done
sub_machine_id=fixture-id sub_allow_http_loopback=true sub_shared_write=false sub_debug_raw=0 sub_debug_retention_hours=24 settings_persist_environment
jq -e '.sub_machine_id=="fixture-id" and .sub_allow_http_loopback=="true" and .sub_shared_write=="false" and .sub_debug_raw=="0" and .sub_debug_retention_hours=="24"' "$SETTING_FILE" >/dev/null || fail 'settings persistence omitted subscription keys'
pass 'one schema lists each key once and persists subscription settings'

# New settings are committed only after the core accepts the candidate config.
cp "$CONFIG_FILE" "$TEST_ROOT/failure-config"
cp "$SETTING_FILE" "$TEST_ROOT/failure-settings"
printf '#!/usr/bin/env bash\nexit 19\n' >"$TEST_ROOT/reject-core"
chmod 700 "$TEST_ROOT/reject-core"
if SINGBOX_BIN="$TEST_ROOT/reject-core" dns_servers='https://check-rejected.example/path' bbr_profile=aggressive render_config >/dev/null 2>&1; then
  fail 'core-check rejection was ignored'
fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/failure-config" || fail 'core rejection replaced configuration'
cmp -s "$SETTING_FILE" "$TEST_ROOT/failure-settings" || fail 'core rejection committed new settings'
pass 'core-check rejection preserves both configuration and settings'
if (
  json_update() { return 1; }
  dns_servers='https://write-failed.example/path' render_config
) >/dev/null 2>&1; then
  fail 'settings-write failure was ignored'
fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/failure-config" || fail 'settings write failure replaced configuration'
cmp -s "$SETTING_FILE" "$TEST_ROOT/failure-settings" || fail 'settings write failure changed settings'
pass 'settings-write failure prevents configuration replacement'

make_cert() {
  local name="$1" cn="$2" san="${3:-}"
  local -a args=()
  [ -z "$san" ] || args=(-addext "subjectAltName=$san")
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -keyout "$TEST_ROOT/$name.key" -out "$TEST_ROOT/$name.crt" -subj "/CN=$cn" "${args[@]}" >/dev/null 2>&1
}
make_cert conflict expected.example 'DNS:other.example'
if cert_covers_host "$TEST_ROOT/conflict.crt" expected.example; then fail 'CN overrode SAN'; fi
cert_covers_host "$TEST_ROOT/conflict.crt" OTHER.EXAMPLE || fail 'DNS SAN case match failed'
make_cert legacy expected.example
cert_covers_host "$TEST_ROOT/legacy.crt" EXPECTED.EXAMPLE || fail 'no-SAN CN fallback failed'
make_cert email expected.example 'email:admin@example.test'
if cert_covers_host "$TEST_ROOT/email.crt" expected.example; then fail 'non-DNS SAN permitted CN fallback'; fi
make_cert wildcard wrong.example 'DNS:*.example.test'
cert_covers_host "$TEST_ROOT/wildcard.crt" a.example.test || fail 'single-label wildcard failed'
if cert_covers_host "$TEST_ROOT/wildcard.crt" a.b.example.test; then fail 'wildcard covered multiple labels'; fi
make_cert ip wrong.example 'IP:127.0.0.1,IP:::1'
cert_covers_host "$TEST_ROOT/ip.crt" 127.0.0.1 || fail 'IPv4 SAN failed'
cert_covers_host "$TEST_ROOT/ip.crt" ::1 || fail 'IPv6 SAN normalization failed'
make_cert ipcn 127.0.0.1
if cert_covers_host "$TEST_ROOT/ipcn.crt" 127.0.0.1; then fail 'IP CN without IP SAN accepted'; fi
make_cert numeric wrong.example 'DNS:127.0.0.1'
if cert_covers_host "$TEST_ROOT/numeric.crt" 127.0.0.1; then fail 'DNS SAN accepted for IP identity'; fi
pass 'certificate SAN precedence, wildcard boundary, and IP identity fixtures'

# Wrong-version cores must be rejected before any source/init/render/check work.
printf '#!/usr/bin/env bash\nif [ "$1" = version ]; then printf "sing-box version 1.14.0-test\\n"; else exit 97; fi\n' >"$TEST_ROOT/wrong-version"
chmod 700 "$TEST_ROOT/wrong-version"
rc=0
SINGBOX_BIN="$TEST_ROOT/wrong-version" bash "$SOURCE_ROOT/tests/accept-1.14.0.sh" >"$TEST_ROOT/version.log" 2>&1 || rc=$?
[ "$rc" = 2 ] || fail 'accept script did not reject inexact core version'
pass 'acceptance requires exactly version 1.14.0'
# Per-render TCP option prefetch must keep the direct-call lookup contract.
jq '. + {tcp:{protocol:"socks5",name:"tcp",port:28444,username:"fixture-user"},
  argo:{protocol:"vless-argo",name:"argo",port:28445,ws_path:"/fixture"}}' "$NODES_FILE" >"$TEST_ROOT/tcp-nodes"
mv "$TEST_ROOT/tcp-nodes" "$NODES_FILE"
jq '. + {tcp:{password:"fixture-password"},argo:{uuid:"00000000-0000-4000-8000-000000000001"}}' "$SECRETS_FILE" >"$TEST_ROOT/tcp-secrets"
mv "$TEST_ROOT/tcp-secrets" "$SECRETS_FILE"
unset -v tcp_fast_open tcp_keep_alive_interval
set_setting tcp_fast_open ''
set_setting tcp_keep_alive_interval ''
render_inbound_for_tag tcp | jq -e '.tcp_fast_open == true and .tcp_keep_alive == "30s"' >/dev/null || fail 'direct call lost TCP defaults'
set_setting tcp_fast_open 0
set_setting tcp_keep_alive_interval invalid
render_inbound_for_tag tcp | jq -e '.tcp_fast_open == false and .tcp_keep_alive == "30s"' >/dev/null || fail 'direct call lost saved TCP normalization'
tcp_fast_open=1 tcp_keep_alive_interval=150ms render_inbound_for_tag tcp | jq -e '.tcp_fast_open == true and .tcp_keep_alive == "150ms"' >/dev/null || fail 'direct call lost TCP environment priority'
tcp_fast_open=1 tcp_keep_alive_interval=invalid render_inbound_for_tag tcp false 2m | jq -e '.tcp_fast_open == false and .tcp_keep_alive == "2m"' >/dev/null || fail 'normalized optional arguments were ignored'
tcp_fast_open=0 tcp_keep_alive_interval=7s render_inbound_for_tag tcp true | jq -e '.tcp_fast_open == true and .tcp_keep_alive == "7s"' >/dev/null || fail 'omitted keepalive argument did not resolve current settings'
pass 'direct calls preserve TCP defaults, saved/env priority, and optional arguments'

set_setting tcp_keep_alive_interval 12s
render_config
jq -e 'all(.inbounds[] | select(has("tcp_fast_open")); .tcp_fast_open == false and .tcp_keep_alive == "12s")' "$CONFIG_FILE" >/dev/null || fail 'first saved TCP render is wrong'
set_setting tcp_fast_open 1
set_setting tcp_keep_alive_interval 2m
render_config
jq -e 'all(.inbounds[] | select(has("tcp_fast_open")); .tcp_fast_open == true and .tcp_keep_alive == "2m")' "$CONFIG_FILE" >/dev/null || fail 'saved TCP values were cached across renders'
tcp_fast_open=0 tcp_keep_alive_interval=150ms render_config
jq -e 'all(.inbounds[] | select(has("tcp_fast_open")); .tcp_fast_open == false and .tcp_keep_alive == "150ms")' "$CONFIG_FILE" >/dev/null || fail 'first environment TCP render is wrong'
tcp_fast_open=1 tcp_keep_alive_interval=3h render_config
jq -e 'all(.inbounds[] | select(has("tcp_fast_open")); .tcp_fast_open == true and .tcp_keep_alive == "3h")' "$CONFIG_FILE" >/dev/null || fail 'environment TCP values were cached across renders'
pass 'consecutive renders reread changed saved and environment TCP values'

# Compare TCP, loopback WebSocket, and UDP nodes against independent direct calls.
tcp_fast_open=0 tcp_keep_alive_interval=150ms render_config
while IFS= read -r tag; do
  tcp_fast_open=0 tcp_keep_alive_interval=150ms render_inbound_for_tag "$tag"
done < <(iter_node_tags) | jq -sS 'sort_by(.tag)' >"$TEST_ROOT/direct-inbounds.json"
jq -S '.inbounds | sort_by(.tag)' "$CONFIG_FILE" >"$TEST_ROOT/batch-inbounds.json"
cmp -s "$TEST_ROOT/direct-inbounds.json" "$TEST_ROOT/batch-inbounds.json" || fail 'batched TCP options changed mixed-protocol inbound output'
pass 'batched mixed-protocol inbounds match direct-call output'

jq -n 'reduce range(0;180) as $idx ({}; .["entry-\($idx)"] = {protocol:"socks5",username:"fixture",port:(30000 + $idx)})' >"$NODES_FILE"
jq 'map_values({password:("x" * 1024)})' "$NODES_FILE" >"$SECRETS_FILE"
render_config || fail 'large render failed'
jq -e '(.inbounds | length) == 180 and (.inbounds[179].users[0].password | length) == 1024' "$CONFIG_FILE" >/dev/null || fail 'large render was truncated'
cp "$CONFIG_FILE" "$TEST_ROOT/large-config"
jq '.bad={protocol:"unknown"}' "$NODES_FILE" >"$TEST_ROOT/bad-nodes"
mv "$TEST_ROOT/bad-nodes" "$NODES_FILE"
if render_config >/dev/null 2>&1; then fail 'partial inbound stream replaced config'; fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/large-config" || fail 'failed stream changed configuration'
printf '%s\n' '{"bad":{"protocol":"socks5","port":30000,"name":"first\nsecond"}}' >"$NODES_FILE"
if render_config >/dev/null 2>&1; then fail 'invalid record separator accepted'; fi
cmp -s "$CONFIG_FILE" "$TEST_ROOT/large-config" || fail 'failed metadata read changed configuration'
pass 'large render bypasses the Linux argument size limit and failed streams preserve configuration'

printf 'PASS: %s configuration regression groups\n' "$passes"
