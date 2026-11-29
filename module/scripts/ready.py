"""Serve a credential-free HTTP readiness result to the NLBs."""
import base64
import json
import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.request import build_opener, HTTPSHandler, ProxyHandler, Request


def reader(host, ca, username, password, tls_enabled=True):
    scheme = "https" if tls_enabled else "http"
    handlers = [ProxyHandler({})]
    if tls_enabled:
        handlers.append(HTTPSHandler(context=ssl.create_default_context(cafile=ca)))
    opener = build_opener(*handlers)
    auth = base64.b64encode(f"{username}:{password}".encode()).decode()
    def get(path):
        req = Request(f"{scheme}://{host}{path}", headers={"Authorization": "Basic " + auth})
        with opener.open(req, timeout=2) as response:
            body = response.read()
            return json.loads(body) if body else None
    return get


def healthy(get, expected):
    get("/api/health/checks/ready-to-serve-clients")
    get("/api/health/checks/local-alarms")
    nodes = get("/api/nodes")
    online = {n["name"] for n in nodes if n.get("running")}
    return len(online & expected) > len(expected) // 2


if __name__ == "__main__":
    cfg = json.loads(Path("/opt/rmq/node.json").read_text())
    expected = {f"rabbit@rmq-{i}.{cfg['domain']}" for i in range(1, cfg["node_count"] + 1)}
    password = json.loads(Path("/opt/rmq/health.json").read_text())["password"]
    tls_enabled = cfg.get("tls_enabled", True)
    port = 15671 if tls_enabled else 15672
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            try:
                local = reader(f"{cfg['host']}.{cfg['domain']}:{port}", "/opt/rmq/config/tls/ca.pem", "health", password, tls_enabled)
                ok = self.path == "/ready" and healthy(local, expected)
            except (OSError, ValueError):
                ok = False
            self.send_response(200 if ok else 503)
            self.end_headers()
            self.wfile.write(b"ready\n" if ok else b"unavailable\n")

        def log_message(self, *args):
            pass
    ThreadingHTTPServer(("", 8080), Handler).serve_forever()
