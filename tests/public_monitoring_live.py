"""Exercise the deployed NGINX routes against the integration suite's live services."""
import base64
import json
import os
from pathlib import Path
import pwd
import ssl
import subprocess
import time
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import build_opener, HTTPSHandler, ProxyHandler, Request


def check_public_monitoring(work, network, domain, targets, ca, tls, prom_url, grafana_url, grafana_auth):
    directory = work / "public-test"
    directory.mkdir()
    # Use the same ports on two loopback addresses, as the EC2 host does on
    # loopback and its private IP. Docker publishes ephemeral backend ports.
    bind_ip = "127.0.0.2"
    prom_port, grafana_port = urlsplit(prom_url).port, urlsplit(grafana_url).port
    scheme = "https" if tls else "http"
    prom = f"{scheme}://{bind_ip}:{prom_port}"
    grafana = f"{scheme}://{bind_ip}:{grafana_port}"
    brokers = {}
    for target in targets:
        host = target.split(":")[0]
        ip = subprocess.check_output(["docker", "inspect", "--format",
                                      "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}",
                                      network + "-" + host], text=True).strip()
        brokers[host.split(".")[0]] = ip
    variables = dict(bind_ip=bind_ip, scheme=scheme, tls=tls, domain=domain, brokers=brokers,
                     prometheus_port=prom_port, grafana_port=grafana_port, metrics_port=int(targets[0].split(":")[1]))
    template = work / "public-nginx.conf.tftpl"
    expression = f"base64encode(templatefile({json.dumps(str(template))}, {json.dumps(variables)}))"
    rendered = subprocess.check_output(["terraform", "console"], input=expression + "\n", text=True, cwd=directory)
    site = base64.b64decode(json.loads(rendered)).decode()
    cert = directory / "rmq.crt"
    ca_file = directory / "ca.pem"
    ca_file.write_text(ca)
    if tls:
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=public-monitoring", "-addext", f"subjectAltName=IP:{bind_ip}",
                        "-keyout", str(directory / "rmq.key"), "-out", str(cert)],
                       check=True, stderr=subprocess.DEVNULL)
    password = os.urandom(18).hex()
    hashed = subprocess.check_output(["openssl", "passwd", "-6", "-stdin"], input=password + "\n", text=True)
    (directory / "rmq-password").write_text("prometheus:" + hashed)
    site = site.replace("/etc/nginx/", str(directory) + "/")
    site = site.replace("/opt/rmq/monitoring/config/prometheus/ca.pem", str(ca_file))
    config = directory / "nginx.conf"
    config.write_text(f"user {pwd.getpwuid(os.geteuid()).pw_name};\npid {directory}/nginx.pid;\n"
                      f"error_log stderr;\nevents {{}}\nhttp {{\n access_log off;\n{site}\n}}\n")
    ctx = ssl.create_default_context(cafile=str(cert)) if tls else None
    opener = build_opener(ProxyHandler({}), HTTPSHandler(context=ctx))
    def get(url, auth=None):
        with opener.open(Request(url, headers=auth or {}), timeout=5) as response:
            return response.read()

    proc = subprocess.Popen(["nginx", "-p", str(directory), "-c", str(config), "-g", "daemon off;"])
    try:
        for _ in range(40):
            if proc.poll() is not None:
                raise RuntimeError("Public monitoring proxy exited during startup")
            try:
                get(prom + "/-/ready")
                break
            except OSError:
                time.sleep(0.25)
        else:
            raise RuntimeError("Public monitoring proxy did not become ready")
        auth = {"Authorization": "Basic " + base64.b64encode(("prometheus:" + password).encode()).decode()}
        for path in ["/api/v1/targets", "/brokers/rmq-1/metrics"]:
            try:
                get(prom + path)
            except HTTPError as exc:
                assert exc.code == 401
            else:
                raise AssertionError(f"Anonymous request succeeded on {path}")
        assert len(json.loads(get(prom + "/api/v1/targets", auth))["data"]["activeTargets"]) == len(targets)
        for broker in brokers:
            assert b"rabbitmq_" in get(f"{prom}/brokers/{broker}/metrics", auth)
        assert json.loads(get(grafana + "/api/health"))["database"] == "ok"
        assert json.loads(get(grafana + "/api/user", grafana_auth))["login"] == "admin"
        print(f"Verified public {scheme.upper()} routes, authentication and metrics for {len(targets)} brokers.", flush=True)
    finally:
        proc.terminate()
        proc.wait(timeout=10)
