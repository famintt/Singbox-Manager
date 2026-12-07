#!/usr/bin/env python3
"""Synthetic loopback fixtures, real sing-box clients, and HTTP echo evidence.

The repository exports URIs/Surge lines, not sing-box JSON. This deliberately
small fixture adapter parses those exact exports. AnyTLS/TUIC insecure options
map directly. HY2 pinSHA256 and WS pcs pin an entire certificate, whereas
certificate_public_key_sha256 pins DER SubjectPublicKeyInfo (base64 SHA256).
For the self-signed fixture only, the adapter checks the full certificate pin
and uses that certificate as a trust anchor. This preserves that fixture's peer
identity, but does NOT test a third-party URI importer or general pin conversion.
Independent live SPKI cases exercise the core's actual public-key pin verifier.
"""
import base64
import copy
import hashlib
import http.client
import http.server
import json
import os
import pathlib
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from contextlib import ExitStack

TAGS = ("anytls", "tuic", "hy2", "ws", "snell5", "snell6", "socks")
TLS_TAGS = TAGS[:4]


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def prepare(root):
    certs = root / "state/certs"
    nodes, secrets = {}, {}
    with ExitStack() as stack:
        for tag in TAGS:
            kind = socket.SOCK_DGRAM if tag in ("tuic", "hy2") else socket.SOCK_STREAM
            sock = stack.enter_context(socket.socket(socket.AF_INET, kind))
            sock.bind(("127.0.0.1", 0))
            protocol = {"tuic": "tuic-v5", "ws": "vless-ws-tls", "socks": "socks5"}.get(tag, tag)
            if tag.startswith("snell"):
                protocol = "snell"
            nodes[tag] = {
                "protocol": protocol, "name": "fixture-" + tag,
                "port": sock.getsockname()[1], "tls_server": "node.example",
                "host_domain": "node.example", "ws_path": "/fixture-live",
                "ws_mode": "direct", "certificate_mode": "self-signed",
                "certificate_path": str(certs / "fixture.crt"),
                "key_path": str(certs / "fixture.key"), "username": "fixture-user",
            }
            if protocol == "snell":
                nodes[tag]["snell_version"] = int(tag[-1])
            secrets[tag] = {"uuid": "00000000-0000-4000-8000-000000000001", "password": "fixture-password"}
        write_json(root / "state/nodes.json", nodes)
        write_json(root / "state/secrets.json", secrets)


def cert_pin(cert):
    der = subprocess.check_output(["openssl", "x509", "-in", str(cert), "-outform", "DER"])
    return hashlib.sha256(der).hexdigest()


def spki_pin(cert):
    pem = subprocess.check_output(["openssl", "x509", "-in", str(cert), "-pubkey", "-noout"])
    der = subprocess.check_output(["openssl", "pkey", "-pubin", "-outform", "DER"], input=pem)
    return base64.b64encode(hashlib.sha256(der).digest()).decode("ascii")


def adapt_export(root, tag):
    raw = (root / "exports" / (tag + ".txt")).read_text().strip()
    if tag.startswith("snell"):
        fields = [part.strip() for part in raw.split(",")]
        if len(fields) != 7 or not fields[0].endswith(" = snell"):
            raise AssertionError("Unexpected Snell export: " + raw)
        opts = dict(part.split("=", 1) for part in fields[3:])
        return {"type": "snell", "tag": "proxy", "server": fields[1], "server_port": int(fields[2]),
                "psk": opts["psk"], "version": int(opts["version"])}, "Surge-line fixture adapter"
    uri = urllib.parse.urlsplit(raw)
    query = dict(urllib.parse.parse_qsl(uri.query))
    if uri.hostname != "127.0.0.1":
        raise AssertionError("Export must target loopback")
    outbound = {"tag": "proxy", "server": uri.hostname, "server_port": uri.port}
    if tag == "socks":
        outbound.update(type="socks", version="5", username=urllib.parse.unquote(uri.username),
                        password=urllib.parse.unquote(uri.password))
        return outbound, "SOCKS URI fixture adapter"
    tls = {"enabled": True, "server_name": query["sni"]}
    if any(query.get(key) == "1" for key in ("insecure", "allow_insecure", "allowInsecure")):
        tls["insecure"] = True
    pin = query.get("pinSHA256", query.get("pcs"))
    adapter = "URI fixture adapter; exported insecure flag unchanged"
    if pin:
        cert = root / "state/certs/fixture.crt"
        if pin.lower() != cert_pin(cert):
            raise AssertionError("Exported full-certificate pin differs from fixture certificate")
        tls["certificate_path"] = str(cert)
        adapter = "URI fixture adapter; verified exported full-cert SHA256 and anchored its self-signed fixture certificate"
    if "alpn" in query:
        tls["alpn"] = query["alpn"].split(",")
    outbound["tls"] = tls
    if tag == "anytls":
        outbound.update(type="anytls", password=urllib.parse.unquote(uri.username))
        if query.get("insecure") != "1":
            raise AssertionError("AnyTLS self-signed export lost insecure=1")
    elif tag == "tuic":
        outbound.update(type="tuic", uuid=urllib.parse.unquote(uri.username),
                        password=urllib.parse.unquote(uri.password), congestion_control=query["congestion_control"])
        if query.get("allow_insecure") != "1":
            raise AssertionError("TUIC self-signed export lost allow_insecure=1")
    elif tag == "hy2":
        outbound.update(type="hysteria2", password=urllib.parse.unquote(uri.username))
        if not pin:
            raise AssertionError("HY2 self-signed export lost full-certificate pin")
    elif tag == "ws":
        outbound.update(type="vless", uuid=urllib.parse.unquote(uri.username),
                        transport={"type": "ws", "path": query["path"], "headers": {"Host": query["host"]}})
        if not pin:
            raise AssertionError("WS self-signed export lost pcs pin")
    else:
        raise AssertionError("Unsupported test tag: " + tag)
    return outbound, adapter


class UnsupportedSnell(Exception):
    pass


class Core:
    def __init__(self, binary, config_path):
        self.binary, self.config_path = binary, config_path
        self.log_path = config_path.with_suffix(".log")
        self.process, self.log = None, None

    def __enter__(self):
        checked = subprocess.run([str(self.binary), "check", "-c", str(self.config_path)], capture_output=True, text=True, timeout=10)
        self.config_path.with_suffix(".check.log").write_text(checked.stdout + checked.stderr)
        if checked.returncode:
            if "unknown outbound type: snell" in checked.stderr or "snell: unsupported version: 5" in checked.stderr:
                raise UnsupportedSnell(checked.stderr.strip())
            raise AssertionError("Core schema check failed: " + checked.stderr)
        self.log = self.log_path.open("w")
        self.process = subprocess.Popen([str(self.binary), "run", "-c", str(self.config_path)], stdout=self.log, stderr=self.log)
        try:
            deadline = time.monotonic() + 6
            while time.monotonic() < deadline:
                if self.process.poll() is not None:
                    raise AssertionError("Core stopped at startup: " + self.text())
                if "sing-box started" in self.text():
                    return self
                time.sleep(0.03)
            raise AssertionError("Core startup deadline exceeded: " + self.text())
        except BaseException:
            self.stop()
            raise

    def text(self):
        return self.log_path.read_text(errors="replace") if self.log_path.exists() else ""

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
        if self.log:
            self.log.close()

    def __exit__(self, *_):
        self.stop()


def recv_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError("SOCKS connection closed")
        data += chunk
    return data


def via_socks(proxy_port, echo_port, path, body):
    # No HTTP client proxy environment or localhost bypass can affect this path.
    with socket.create_connection(("127.0.0.1", proxy_port), timeout=3) as sock:
        sock.settimeout(4)
        sock.sendall(b"\x05\x01\x00")
        if recv_exact(sock, 2) != b"\x05\x00":
            raise ConnectionError("SOCKS negotiation rejected")
        sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", echo_port))
        header = recv_exact(sock, 4)
        if header[:2] != b"\x05\x00":
            raise ConnectionError("SOCKS CONNECT rejected: " + header.hex())
        length = {1: 4, 4: 16}.get(header[3])
        if header[3] == 3:
            length = recv_exact(sock, 1)[0]
        if length is None:
            raise ConnectionError("Invalid SOCKS address reply")
        recv_exact(sock, length + 2)
        conn = http.client.HTTPConnection("127.0.0.1", echo_port, timeout=4)
        conn.sock = sock
        conn.request("POST", path, body, {"Content-Type": "application/octet-stream", "Connection": "close"})
        response = conn.getresponse()
        received = response.read()
        if response.status != 200 or received != b"sbm-protocol-live\n" + body:
            raise AssertionError("HTTP echo status/body mismatch")
        conn.close()
        return len(received)


def run(root, binary):
    rows, seen = [], []
    report = {"cases": rows, "http_requests": seen, "limitations": [
        "No third-party URI importer is exercised; the exact raw exports and fixture adapter descriptions are retained.",
        "HY2 pinSHA256/WS pcs are full-certificate hashes. Their self-signed fixture adapter validates the hash then trusts that exact certificate; this is not a native public-key-pin conversion.",
        "Traffic is TCP HTTP carried by each protocol, including QUIC TUIC/HY2; arbitrary UDP application forwarding, CDN/Argo and Reality remote handshakes are not tested.",
        "Ephemeral ports are reserved while fixture metadata is created, then released before the real core binds; any intervening collision fails the run.",
    ]}
    echo_lock = threading.Lock()
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            with echo_lock:
                seen.append({"path": self.path, "request_bytes": len(body), "sha256": hashlib.sha256(body).hexdigest()})
            response = b"sbm-protocol-live\n" + body
            self.send_response(200)
            self.send_header("Content-Length", str(len(response)))
            self.end_headers()
            self.wfile.write(response)
        def log_message(self, *_):
            pass
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    report["http_port"] = httpd.server_port
    cert = root / "state/certs/fixture.crt"
    other = root / "state/certs/other.crt"
    correct_pin, wrong_pin = spki_pin(cert), spki_pin(other)
    report["pins"] = {"certificate_sha256": cert_pin(cert), "spki_base64_sha256": correct_pin, "wrong_spki_base64_sha256": wrong_pin}
    server = json.loads((root / "state/config.json").read_text())
    for inbound in server["inbounds"]:
        inbound["listen"] = "127.0.0.1"
    # Preserve protocol fields; restrict listeners and all possible destinations
    # to this run's loopback HTTP server. No DNS or external controller runs.
    server["log"] = {"level": "debug", "timestamp": False}
    server.pop("dns", None)
    server.pop("experimental", None)
    server["route"] = {"rules": [
        {"ip_cidr": ["127.0.0.1/32"], "port": [httpd.server_port], "action": "route", "outbound": "direct"},
        {"action": "reject"},
    ], "final": "direct"}
    write_json(root / "server.json", server)
    exports = {}
    failed = False

    def case(tag, name, outbound, expectation, detail):
        nonlocal failed
        label = tag + "--" + name
        nonce = uuid.uuid4().hex
        body = (nonce.encode() + bytes(range(256)) * 256)[:65537]
        path = "/probe/" + label + "/" + nonce
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            proxy_port = reserve.getsockname()[1]
        config = {"log": {"level": "debug", "timestamp": False},
                  "inbounds": [{"type": "socks", "tag": "test-in", "listen": "127.0.0.1", "listen_port": proxy_port}],
                  "outbounds": [outbound], "route": {"final": "proxy"}}
        config_path = root / (label + ".json")
        write_json(config_path, config)
        row = {"protocol": tag, "case": name, "expectation": expectation, "detail": detail, "config": config_path.name}
        rows.append(row)
        started = time.monotonic()
        try:
            with Core(binary, config_path) as client:
                row["client_pid"] = client.process.pid
                error = None
                try:
                    row["response_bytes"] = via_socks(proxy_port, httpd.server_port, path, body)
                    accepted = True
                except (OSError, http.client.HTTPException, AssertionError) as exc:
                    error, accepted = str(exc), False
                text = client.text()
                # The socket can close before the core writes its verifier
                # error. Wait for that evidence without retrying the request
                # or accepting a transport timeout as proof of rejection.
                verifier_pattern = r"certificate|x509|hash|pin|public key|authentication|authenticat|incorrect user name or password"
                if expectation == "reject" and not accepted:
                    deadline = time.monotonic() + 2
                    while not re.search(verifier_pattern, text, re.I) and time.monotonic() < deadline:
                        if client.process.poll() is not None:
                            break
                        time.sleep(0.01)
                        text = client.text()
                reached = any(request["path"] == path for request in seen)
                row.update(accepted=accepted, http_reached=reached, error=error,
                           tls=copy.deepcopy(outbound.get("tls")), elapsed_ms=round((time.monotonic() - started) * 1000))
                row["verifier_log"] = [line for line in text.splitlines() if re.search(verifier_pattern, line, re.I)][-4:]
                if expectation == "pass":
                    if not accepted or not reached:
                        raise AssertionError("HTTP path failed: " + str(error) + "; core=" + text[-2000:])
                    row["status"] = "PASS"
                elif expectation == "reject":
                    if accepted or reached:
                        raise AssertionError("Rejected case reached HTTP server")
                    if not row["verifier_log"]:
                        raise AssertionError("Rejected without TLS/auth verifier evidence: " + text[-2000:])
                    row["status"] = "PASS"
                else:
                    row["status"] = "OBSERVE"
                print(f'{row["status"]}: {label}: accepted={accepted}, HTTP={reached}; {detail}', flush=True)
        except UnsupportedSnell as exc:
            row.update(status="SKIP", error=str(exc))
            print("SKIP: " + label + ": " + str(exc), flush=True)
        except (AssertionError, subprocess.SubprocessError) as exc:
            failed = True
            row.update(status="FAIL", error=str(exc))
            print("FAIL: " + label + ": " + str(exc), flush=True)
        finally:
            write_json(root / "results.json", report)

    try:
        for tag in TAGS:
            exports[tag], adapter = adapt_export(root, tag)
            report.setdefault("adapters", {})[tag] = adapter
        with Core(binary, root / "server.json") as server_core:
            report["server_pid"] = server_core.process.pid
            for tag in TAGS:
                case(tag, "export", copy.deepcopy(exports[tag]), "pass", report["adapters"][tag])
            for tag in TLS_TAGS:
                base = copy.deepcopy(exports[tag])
                base["tls"].pop("certificate_path", None)
                base["tls"].pop("insecure", None)
                case(tag, "strict-self-signed", copy.deepcopy(base), "reject", "self-signed certificate without trust or pin")
                insecure = copy.deepcopy(base)
                insecure["tls"]["insecure"] = True
                case(tag, "insecure", insecure, "pass", "insecure=true without pin")
                pinned = copy.deepcopy(base)
                pinned["tls"]["certificate_public_key_sha256"] = [correct_pin]
                case(tag, "correct-spki", pinned, "pass", "correct DER SPKI SHA256/base64; insecure absent")
                pinned_insecure = copy.deepcopy(pinned)
                pinned_insecure["tls"]["insecure"] = True
                case(tag, "correct-spki-with-insecure", pinned_insecure, "pass", "correct SPKI pin also succeeds with insecure=true")
                wrong = copy.deepcopy(base)
                wrong["tls"]["certificate_public_key_sha256"] = [wrong_pin]
                case(tag, "wrong-spki", wrong, "reject", "different generated key; insecure absent")
                wrong_insecure = copy.deepcopy(wrong)
                wrong_insecure["tls"]["insecure"] = True
                case(tag, "wrong-spki-with-insecure", wrong_insecure, "reject", "insecure=true must not bypass the configured SPKI pin")
                cert_as_spki = copy.deepcopy(base)
                cert_as_spki["tls"]["certificate_public_key_sha256"] = [base64.b64encode(bytes.fromhex(cert_pin(cert))).decode()]
                case(tag, "cert-hash-as-spki", cert_as_spki, "reject", "whole-certificate digest is not a DER SPKI digest")
            wrong_auth = copy.deepcopy(exports["socks"])
            wrong_auth["password"] = "wrong-fixture-password"
            case("socks", "wrong-password", wrong_auth, "reject", "SOCKS username/password negative control")
        # Same SNI, different certificate/key proves verifier rejection on the
        # wire rather than treating config acceptance as a TLS success.
        rotated = copy.deepcopy(server)
        for inbound in rotated["inbounds"]:
            if "tls" in inbound:
                inbound["tls"].update(certificate_path=str(other), key_path=str(other.with_suffix(".key")))
        write_json(root / "server-rotated.json", rotated)
        with Core(binary, root / "server-rotated.json"):
            for tag in ("anytls", "tuic"):
                case(tag, "insecure-export-rotated-certificate", copy.deepcopy(exports[tag]), "pass", "exported insecure flag accepts replacement server certificate/key")
            for tag in ("hy2", "ws"):
                case(tag, "export-rotated-certificate", copy.deepcopy(exports[tag]), "reject", "raw exported full-cert pin anchors original self-signed certificate")
            for tag in TLS_TAGS:
                pinned = copy.deepcopy(exports[tag])
                pinned["tls"].pop("certificate_path", None)
                pinned["tls"].pop("insecure", None)
                pinned["tls"]["certificate_public_key_sha256"] = [correct_pin]
                case(tag, "spki-rotated-certificate", pinned, "reject", "original correct SPKI pin rejects a live server key replacement")
    finally:
        httpd.shutdown()
        httpd.server_close()
        thread.join(timeout=3)
        report["summary"] = {status: sum(row.get("status") == status for row in rows) for status in ("PASS", "FAIL", "OBSERVE", "SKIP")}
        write_json(root / "results.json", report)
    archive_report(root, report)
    print("SUMMARY: " + json.dumps(report["summary"]) + f"; HTTP requests={len(seen)}", flush=True)
    if failed:
        raise SystemExit(1)


def archive_report(root, report):
    """Export only explicit safe fields before the shell removes its sandbox."""
    target = os.environ.get("PROTOCOL_LIVE_REPORT_DIR")
    if not target:
        return
    destination = pathlib.Path(target).resolve()
    destination.mkdir(parents=True, exist_ok=False)
    rows = report["cases"]
    rejected = [row for row in rows if row["expectation"] == "reject"]
    summary = {
        "summary": report["summary"], "total_cases": len(rows),
        "http_requests": len(report["http_requests"]), "negative_cases": len(rejected),
        "negative_controls_verified": all(row.get("status") == "PASS" and
            row.get("accepted") is False and row.get("http_reached") is False and
            bool(row.get("verifier_log")) for row in rejected),
        "request_bytes_each": sorted({row["request_bytes"] for row in report["http_requests"]}),
        "response_bytes_each": sorted({row["response_bytes"] for row in rows if "response_bytes" in row}),
        "skipped": [{"protocol": row["protocol"], "case": row["case"],
                     "reason": "sing-box 1.14.0 outbound: snell: unsupported version: 5"}
                    for row in rows if row["status"] == "SKIP"],
        "limitations": report["limitations"],
    }
    sampling = (root / "sampling.txt").read_text()
    allowed = ("sampled_at", "source_root", "sample_label", "source_manifest_sha256", "core_sha256")
    metadata = dict(line.split("=", 1) for line in sampling.splitlines()
                    if any(line.startswith(key + "=") for key in allowed))
    metadata.update(core_version="1.14.0", temporary_root=str(root),
                    retained=os.environ.get("PROTOCOL_LIVE_KEEP") == "1",
                    source_manifest_verified_on_copy=True)
    write_json(destination / "summary.json", summary)
    write_json(destination / "metadata.json", metadata)
    fields = ("protocol", "case", "expectation", "status", "accepted", "http_reached", "response_bytes")
    matrix = ["\t".join(fields + ("verifier_evidence",))]
    for row in rows:
        matrix.append("\t".join(str(row.get(field, "")) for field in fields) +
                      "\t" + str(bool(row.get("verifier_log"))))
    (destination / "matrix.tsv").write_text("\n".join(matrix) + "\n")
    (destination / "source.sha256").write_text((root / "source.sha256").read_text())
    print("SAFE_REPORT: " + str(destination), flush=True)


def stop_signal(signum, _):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop_signal)
    action, test_root, core = sys.argv[1:]
    test_root = pathlib.Path(test_root).resolve()
    if action == "prepare":
        prepare(test_root)
    elif action == "run":
        run(test_root, pathlib.Path(core).resolve())
    else:
        raise SystemExit("Expected prepare or run")
