#!/usr/bin/env bash
# Offline hot-path comparison. Required: BASELINE_ROOT, CANDIDATE_ROOT,
# SINGBOX_BIN (verified 1.14.0). Optional: BENCH_ROOT (new native-Linux dir),
# BENCH_REPEATS=7, BENCH_WARMUPS=2, BENCH_SIZES=1,10,100.
set -eEuo pipefail
umask 077

worker() {
  local root="$1" variant="$2" count="$3" operation="$4" phase="$5" iteration="$6"
  local run="$root/runs/$count-$operation-$phase-$iteration-$variant" start end elapsed
  export SOURCE_ROOT="$root/sources/$variant" BASE_DIR="$run/state" LIB_DIR="$run/lib"
  export CERT_DIR="$run/state/certs" LOG_DIR="$run/state/logs" RUNTIME_DIR="$run/state/runtime"
  export NODES_FILE="$run/state/nodes.json" SECRETS_FILE="$run/state/secrets.json"
  export CONFIG_FILE="$run/state/config.json" SETTING_FILE="$run/state/settings.json" LOCK_FILE="$run/state/.lock"
  export CLOUDFLARED_BIN="$run/no-cloudflared" PUBLIC_IP_CACHE=203.0.113.10
  export server_ip=203.0.113.10 direct_host=203.0.113.10 clash_api=off bbr_profile=conservative
  export dns_servers=https://1.1.1.1/dns-query,https://dns.google/dns-query
  mkdir -p "$run/state"
  cp "$root/fixtures/$count/nodes.json" "$NODES_FILE"
  cp "$root/fixtures/$count/secrets.json" "$SECRETS_FILE"
  cp "$root/fixtures/settings.json" "$SETTING_FILE"
  # shellcheck source=/dev/null
  . "$SOURCE_ROOT/lib/env.sh"
  sbm_load_all
  init_storage
  start="${EPOCHREALTIME/./}"
  case "$operation" in
    render) render_config >"$run/operation.log" 2>&1 ;;
    links) sub_command "$run/subscription.txt" >"$run/operation.log" 2>&1 ;;
    *) return 2 ;;
  esac
  end="${EPOCHREALTIME/./}"
  elapsed=$((end - start))
  [ "$elapsed" -gt 0 ]
  if [ "$operation" = render ]; then
    "$SINGBOX_BIN" check -c "$CONFIG_FILE" >"$run/core-check.log" 2>&1
  fi
  # Extra validation is deliberately outside the measured interval.
  python3 - "$run" "$root/fixtures/$count" "$operation" <<'PY'
import base64, json, pathlib, sys, urllib.parse
run, fixture, op = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
nodes = json.loads((fixture / "nodes.json").read_text())
for filename in ("nodes.json", "secrets.json"):
    assert (run / "state" / filename).read_bytes() == (fixture / filename).read_bytes(), filename + " changed"
if op == "render":
    config = json.loads((run / "state/config.json").read_text())
    assert len(config["inbounds"]) == len(nodes), "inbound count mismatch"
    assert {v["tag"] for v in config["inbounds"]} == set(nodes), "inbound tags mismatch"
else:
    lines = [s for s in base64.b64decode((run / "subscription.txt").read_text()).decode().splitlines() if s]
    assert len(lines) == len(nodes), "link count mismatch"
    expected = {v["name"]: v for v in nodes.values()}
    seen = set()
    schemes = {"vless-reality":"vless", "vless-ws-tls":"vless", "vless-xudp":"vless", "vless-argo":"vless", "anytls":"anytls", "tuic-v5":"tuic", "hy2":"hysteria2", "socks5":"socks5"}
    for line in lines:
        if " = snell, " in line:
            name = line.split(" = snell, ", 1)[0]
            node = expected[name]
            assert node["protocol"] == "snell"
            assert f", {node['port']}, " in line
            assert f"version={node['snell_version']}" in line and "psk=fixture-password" in line
        else:
            parsed = urllib.parse.urlsplit(line)
            name = urllib.parse.unquote(parsed.fragment)
            node = expected[name]
            assert parsed.scheme == schemes[node["protocol"]], "link scheme mismatch"
            assert parsed.hostname == ("argo.example.com" if node["protocol"] == "vless-argo" else "203.0.113.10")
            assert parsed.port == (443 if node["protocol"] == "vless-argo" else node["port"])
            assert parsed.username, "missing link credential"
        assert name not in seen, "duplicate node export"
        seen.add(name)
    assert seen == set(expected), "missing node exports"
(run / "validated.json").write_text(json.dumps({"operation":op,"nodes":len(nodes),"status":"passed"})+"\n")
PY
  printf '%s\t%s\t%s\t%s\t%s\t%s\tpassed\n' "$count" "$operation" "$phase" "$iteration" "$variant" "$elapsed"
}

if [ "${1:-}" = --worker ]; then
  shift
  worker "$@"
  exit
fi

: "${BASELINE_ROOT:?Set BASELINE_ROOT to the fixed baseline export}"
: "${CANDIDATE_ROOT:?Set CANDIDATE_ROOT to the candidate source tree}"
: "${SINGBOX_BIN:?Set SINGBOX_BIN to an already verified executable 1.14.0 core}"
BENCH_REPEATS="${BENCH_REPEATS:-7}"
BENCH_WARMUPS="${BENCH_WARMUPS:-2}"
BENCH_SIZES="${BENCH_SIZES:-1,10,100}"
[[ "$BENCH_REPEATS" =~ ^[1-9][0-9]*$ && "$BENCH_WARMUPS" =~ ^[0-9]+$ ]] || exit 2
for tool in jq openssl python3 sha256sum cp; do
  command -v "$tool" >/dev/null || { printf 'Missing dependency: %s\n' "$tool" >&2; exit 2; }
done
[ -x "$SINGBOX_BIN" ] || exit 2
version="$("$SINGBOX_BIN" version | sed -n '1s/^sing-box version //p')"
[ "$version" = 1.14.0 ] || { printf 'Expected core 1.14.0; got %s\n' "$version" >&2; exit 2; }
for name in BASELINE_ROOT CANDIDATE_ROOT SINGBOX_BIN; do
  value="${!name}"
  printf -v "$name" '%s/%s' "$(cd -- "$(dirname -- "$value")" && pwd -P)" "$(basename -- "$value")"
done
export SINGBOX_BIN
BENCH_ROOT="${BENCH_ROOT:-$HOME/work/sbm-benchmark-$(date -u +%Y%m%dT%H%M%SZ)}"
case "$BENCH_ROOT" in /mnt/*) printf 'BENCH_ROOT must be on the native Linux filesystem.\n' >&2; exit 2 ;; esac
[ ! -e "$BENCH_ROOT" ] || { printf 'Refusing to overwrite existing BENCH_ROOT: %s\n' "$BENCH_ROOT" >&2; exit 2; }
mkdir -p "$BENCH_ROOT"; BENCH_ROOT="$(cd "$BENCH_ROOT" && pwd -P)"
case "$BENCH_ROOT" in /mnt/*) printf 'Resolved BENCH_ROOT is on a Windows mount.\n' >&2; exit 2 ;; esac
printf 'Benchmark output: %s\n' "$BENCH_ROOT"
mkdir -p "$BENCH_ROOT/sources" "$BENCH_ROOT/fixtures" "$BENCH_ROOT/runs"
cp -- "${BASH_SOURCE[0]}" "$BENCH_ROOT/benchmark.sh"

# Reject changes during source copying rather than silently measuring them.
fingerprint() {
  (cd "$1"; find lib -type f -name '*.sh' -print0; for f in sb.sh install.sh watchdog.sh VERSION; do
    [ ! -f "$f" ] || printf '%s\0' "$f"
  done) | sort -z | (cd "$1"; xargs -0 sha256sum)
}
for variant in baseline candidate; do
  if [ "$variant" = baseline ]; then src="$BASELINE_ROOT"; else src="$CANDIDATE_ROOT"; fi
  [ -f "$src/lib/env.sh" ] || exit 2
  fingerprint "$src" >"$BENCH_ROOT/$variant.before.sha256"
  mkdir -p "$BENCH_ROOT/sources/$variant"
  cp -a -- "$src/lib" "$BENCH_ROOT/sources/$variant/lib"
  for f in sb.sh install.sh watchdog.sh VERSION .exported-commit; do
    [ ! -f "$src/$f" ] || cp -a -- "$src/$f" "$BENCH_ROOT/sources/$variant/$f"
  done
  fingerprint "$src" >"$BENCH_ROOT/$variant.after.sha256"
  fingerprint "$BENCH_ROOT/sources/$variant" >"$BENCH_ROOT/$variant.sha256"
  cmp "$BENCH_ROOT/$variant.before.sha256" "$BENCH_ROOT/$variant.after.sha256"
  cmp "$BENCH_ROOT/$variant.before.sha256" "$BENCH_ROOT/$variant.sha256"
done
sha256sum "$SINGBOX_BIN" >"$BENCH_ROOT/core.sha256"
{
  date -u +%FT%TZ
  uname -a
  bash --version | head -n 1
  jq --version
  python3 --version
  openssl version
  "$SINGBOX_BIN" version
  if command -v lscpu >/dev/null; then lscpu; fi
} >"$BENCH_ROOT/environment.txt"
printf '%s\n' "$BASELINE_ROOT" >"$BENCH_ROOT/baseline.source-path"
printf '%s\n' "$CANDIDATE_ROOT" >"$BENCH_ROOT/candidate.source-path"
printf '%s\n' "$BENCH_REPEATS" >"$BENCH_ROOT/repeats"
printf '%s\n' "$BENCH_WARMUPS" >"$BENCH_ROOT/warmups"

# Generate synthetic keys/certificate and complete fixtures before any timing.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -keyout "$BENCH_ROOT/fixtures/fixture.key" -out "$BENCH_ROOT/fixtures/fixture.crt" \
  -subj /CN=node.example -addext subjectAltName=DNS:node.example >/dev/null 2>&1
pair="$("$SINGBOX_BIN" generate reality-keypair)"
private="$(printf '%s\n' "$pair" | sed -n 's/^PrivateKey: //p')"
public="$(printf '%s\n' "$pair" | sed -n 's/^PublicKey: //p')"
[ -n "$private" ] && [ -n "$public" ] || exit 1
python3 - "$BENCH_ROOT" "$BENCH_SIZES" "$private" "$public" <<'PY'
import collections, json, pathlib, sys
root, sizes, private, public = pathlib.Path(sys.argv[1]), [int(n) for n in sys.argv[2].split(",")], sys.argv[3], sys.argv[4]
assert sizes and len(sizes) == len(set(sizes)) and all(0 < n <= 1000 for n in sizes)
cycle = ["vless-reality","vless-ws-tls","anytls","snell5","snell6","xudp-reality","xudp-tls","vless-argo","tuic-v5","hy2","socks5"]
(root/"sizes").write_text("\n".join(map(str,sizes))+"\n")
(root/"fixtures/settings.json").write_text(json.dumps({"server_ip":"203.0.113.10","direct_host":"203.0.113.10","dns_servers":"https://1.1.1.1/dns-query,https://dns.google/dns-query","bbr_profile":"conservative","clash_api":"off"})+"\n")
for count in sizes:
    nodes, secrets, mix = {}, {}, collections.Counter()
    folder = root / "fixtures" / str(count)
    folder.mkdir()
    for i in range(count):
        kind, tag = cycle[i % len(cycle)], f"node-{i+1:04}"
        protocol = "snell" if kind.startswith("snell") else "vless-xudp" if kind.startswith("xudp") else kind
        node = {"protocol":protocol,"name":f"fixture-{i+1:04}-{kind}","port":31001+i,"tls_server":"node.example","host_domain":"node.example","reality_server":"www.example.com","public_key":public,"short_id":"abcd,1234","ws_path":"/fixture","ws_mode":"direct","certificate_mode":"self-signed","certificate_path":str(root/"fixtures/fixture.crt"),"key_path":str(root/"fixtures/fixture.key"),"endpoint_domain":"argo.example.com","cdn_port":443,"username":"fixture-user"}
        secret = {"uuid":"00000000-0000-4000-8000-000000000001","password":"fixture-password","private_key":private}
        if kind.startswith("snell"): node["snell_version"] = int(kind[-1])
        if kind == "xudp-tls": node["reality_server"], secret["private_key"] = "", ""
        nodes[tag], secrets[tag] = node, secret
        mix[kind] += 1
    for filename, data in (("nodes.json",nodes),("secrets.json",secrets),("mix.json",mix)):
        (folder/filename).write_text(json.dumps(data,sort_keys=True,indent=2)+"\n")
PY
find "$BENCH_ROOT/fixtures" -type f -print0 | sort -z | xargs -0 sha256sum >"$BENCH_ROOT/fixtures.sha256"
printf 'nodes\toperation\tphase\titeration\tvariant\telapsed_us\tvalidation\n' >"$BENCH_ROOT/raw.tsv"

# Fresh shell/state per sample; alternate version order, never overlap timers.
while IFS= read -r count; do
  for operation in render links; do
    for phase in warmup measured; do
      if [ "$phase" = warmup ]; then total="$BENCH_WARMUPS"; else total="$BENCH_REPEATS"; fi
      for ((iteration=1; iteration<=total; iteration++)); do
        if ((iteration % 2)); then order=(baseline candidate); else order=(candidate baseline); fi
        for variant in "${order[@]}"; do
          env -i HOME="$HOME" PATH="$PATH" LANG=C.UTF-8 SINGBOX_BIN="$SINGBOX_BIN" \
            bash "$BENCH_ROOT/benchmark.sh" --worker "$BENCH_ROOT" "$variant" "$count" "$operation" "$phase" "$iteration" \
            >>"$BENCH_ROOT/raw.tsv"
        done
        printf 'Validated nodes=%s op=%s phase=%s sample=%s/%s\n' "$count" "$operation" "$phase" "$iteration" "$total"
      done
    done
  done
done <"$BENCH_ROOT/sizes"

python3 - "$BENCH_ROOT" <<'PY'
import csv, hashlib, json, pathlib, statistics, sys
root = pathlib.Path(sys.argv[1])
rows = list(csv.DictReader((root/"raw.tsv").open(),delimiter="\t"))
repeats, warmups = int((root/"repeats").read_text()), int((root/"warmups").read_text())
sizes = [int(n) for n in (root/"sizes").read_text().splitlines()]
assert len(rows) == len(sizes)*2*2*(repeats+warmups)
assert all(r["validation"]=="passed" for r in rows)
summary = []
for count in sizes:
    for operation in ("render","links"):
        entry = {"nodes":count,"operation":operation}
        for variant in ("baseline","candidate"):
            times = [int(r["elapsed_us"])/1000 for r in rows if int(r["nodes"])==count and r["operation"]==operation and r["variant"]==variant and r["phase"]=="measured"]
            assert len(times)==repeats
            entry[variant] = {"samples_ms":times,"median_ms":statistics.median(times),"min_ms":min(times),"max_ms":max(times),"mean_ms":statistics.mean(times),"stdev_ms":statistics.pstdev(times)}
        entry["candidate_over_baseline"] = entry["candidate"]["median_ms"]/entry["baseline"]["median_ms"]
        entry["median_change_percent"] = (entry["candidate_over_baseline"]-1)*100
        summary.append(entry)
(root/"summary.json").write_text(json.dumps(summary,indent=2)+"\n")
lines = ["# Render / links benchmark", "", f"{repeats} measured samples + {warmups} warmups per size, operation, and version.","", "Elapsed wall time uses Bash EPOCHREALTIME microsecond counter differences, reported as ms. Only the production function call is timed. Module loading, per-call storage and fixture copying, and extra validation are excluded. render_config's own real sing-box check is included. sub_command includes its own init_storage, link building, base64, output and status generation.", "", "| Nodes | Operation | Baseline median ms (min–max) | Candidate median ms (min–max) | Median change |", "|---:|---|---:|---:|---:|"]
for s in summary:
    a,b=s["baseline"],s["candidate"]
    lines.append(f"| {s['nodes']} | {s['operation']} | {a['median_ms']:.3f} ({a['min_ms']:.3f}–{a['max_ms']:.3f}) | {b['median_ms']:.3f} ({b['min_ms']:.3f}–{b['max_ms']:.3f}) | {s['median_change_percent']:+.2f}% |")
lines += ["", "Every warmup and measured result passed validation. Each render passed an additional real 1.14.0 check and exact inbound count/tag check; each subscription was decoded and checked for exact node name/count, scheme, address, port, and nonempty credentials. Source metadata remained byte-identical to the shared fixtures.", "", "Fixtures cycle through Reality, direct WS-TLS, AnyTLS, Snell v5/v6, legacy XUDP Reality/TLS, Argo WS, TUIC v5, Hysteria2, and SOCKS5. The one-node case is Reality. The 10-node case contains the first ten branches; the 100-node case covers all eleven. Details and exact inputs are in fixtures/. Synthetic keys and certificate are generated once outside timing and shared by both versions. Explicit DNS/BBR settings and literal documentation IP avoid public-IP discovery; Clash API is disabled to avoid unrelated port selection.", "", "Each sample uses a fresh shell and isolated state; version order alternates per pair. OS file caches are warmed, with no drop_caches, CPU pinning, or concurrent benchmark jobs. WSL scheduling and host load remain noise sources. This measures generation/check/export latency only, not throughput, client import/handshake success, networking, service startup, or overall CLI startup. No optimization is asserted.", "", "## Provenance", ""]
for variant in ("baseline","candidate"):
    manifest=root/f"{variant}.sha256"
    lines.append(f"- {variant} module/entry manifest SHA-256: {hashlib.sha256(manifest.read_bytes()).hexdigest()}")
    marker=root/"sources"/variant/".exported-commit"
    if marker.exists(): lines.append(f"- {variant} exported commit: {marker.read_text().strip()}")
lines += ["", "See raw.tsv for every elapsed value and call order; summary.json for full statistics; environment.txt for tools/core/CPU; core.sha256 and *.sha256 for fingerprints. Candidate is exactly the frozen manifest, not an assertion about later working-tree revisions."]
(root/"report.md").write_text("\n".join(lines)+"\n")
print("\n".join(lines[:15]))
PY
printf 'COMPLETE: %s/report.md\n' "$BENCH_ROOT"
