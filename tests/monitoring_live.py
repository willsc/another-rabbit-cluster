"""Verify the provisioned Grafana dashboard and alerts against the running brokers."""
import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen
import uuid

from public_monitoring_live import check_public_monitoring


def check_monitoring(root, network, domain, ca, tls, prefixed, nodes, public_access=False):
    source = Path(__file__).resolve().parents[1] / "module" / "monitoring"
    work = root / "monitoring"
    shutil.copytree(source, work)
    spec = importlib.util.spec_from_file_location("monitoring_config", work / "configure.py")
    generator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(generator)
    metrics_port = 15691 if tls else 15692
    prometheus_port, grafana_port = (19090, 13000) if prefixed else (9090, 3000)
    targets = [f"rmq-{i}.{domain}:{metrics_port}" for i in range(1, nodes + 1)]
    config = dict(domain=domain, tls_enabled=tls, monitoring=dict(targets=targets,
                  prometheus_port=prometheus_port, grafana_port=grafana_port))
    password = uuid.uuid4().hex
    # Match the systemd bootstrap's directory creation permissions.
    old_mask = os.umask(0o022)
    try:
        generator.configure(work, config, ca, password)
    finally:
        os.umask(old_mask)
    for service, uid in [("prometheus", 65534), ("grafana", 472)]:
        data = work / "data" / service
        data.mkdir(parents=True)
        os.chown(data, uid, uid)
    # Reuse the test broker network. Publish on ephemeral loopback ports to allow
    # multiple independent integration runs on the same Docker daemon.
    override = work / "integration.yaml"
    override.write_text(f"""networks:
  default:
    name: {network}
    external: true
services:
  prometheus:
    ports: !override ["127.0.0.1::9090"]
  grafana:
    ports: !override ["127.0.0.1::3000"]
""")
    base = ["docker", "compose", "-p", network + "-monitor", "-f", "compose.yaml"]
    env = dict(os.environ, MONITORING_DATA=str(work / "data"))
    config_out = subprocess.check_output(base + ["config", "--format", "json"], cwd=work, env=env)
    services = json.loads(config_out)["services"]
    for service, port in [("prometheus", prometheus_port), ("grafana", grafana_port)]:
        binding, = services[service]["ports"]
        assert binding["host_ip"] == "127.0.0.1" and int(binding["published"]) == port

    def compose(*args, capture=False):
        return subprocess.run(base + ["-f", str(override), *args], check=True,
                              text=True, cwd=work, env=env, stdout=subprocess.PIPE if capture else None)

    def fetch(url, headers=None):
        with urlopen(Request(url, headers=headers or {}), timeout=4) as response:
            return json.load(response)

    try:
        compose("run", "--rm", "--no-deps", "--entrypoint", "promtool", "prometheus",
                "check", "config", "/etc/prometheus/prometheus.yml")
        compose("up", "-d")
        prom = "http://" + compose("port", "prometheus", "9090", capture=True).stdout.strip()
        grafana = "http://" + compose("port", "grafana", "3000", capture=True).stdout.strip()
        auth = {"Authorization": "Basic " + base64.b64encode(("admin:" + password).encode()).decode()}

        def query(expr):
            return fetch(prom + "/api/v1/query?" + urlencode({"query": expr}))["data"]["result"]

        for attempt in range(60):
            try:
                rows = query('up{job="rabbitmq"}')
                if {r["metric"]["instance"] for r in rows if r["value"][1] == "1"} == set(targets):
                    dashboard = fetch(grafana + "/api/dashboards/uid/rabbitmq-cluster", auth)["dashboard"]
                    break
            except OSError:
                pass
            time.sleep(2)
        else:
            raise RuntimeError(f"Monitoring did not become ready: {fetch(prom + '/api/v1/targets')}")
        datasource = fetch(grafana + "/api/datasources/uid/rmq-prometheus", auth)
        assert datasource["url"] == "http://prometheus:9090"
        rules = fetch(prom + "/api/v1/rules")["data"]["groups"]
        assert {r["name"] for group in rules for r in group["rules"]} == {"RabbitMQBrokerUnreachable", "RabbitMQScrapeMajorityLost"}
        for panel in dashboard["panels"]:
            for target in panel["targets"]:
                assert query(target["expr"]), f"No samples for {panel['title']}"
        if public_access:
            check_public_monitoring(work, network, domain, targets, ca, tls, prom, grafana, auth)
        print(f"Verified {nodes} live scrapes, Prometheus rules and the provisioned Grafana dashboard.", flush=True)
    except BaseException:
        compose("logs", "--tail", "25")
        raise
    finally:
        compose("down")
