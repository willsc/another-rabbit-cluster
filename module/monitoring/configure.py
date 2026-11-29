"""Provision the per-node scrape job and Grafana's datasource and dashboard provider."""
import json
import os
from pathlib import Path
import tempfile


def write_yaml(path, config):
    # JSON is a YAML subset. Both services accept it without additional host packages.
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(config, indent=2) + "\n")
    path.chmod(0o644)


def configure(root, cfg, ca, password):
    monitoring = cfg["monitoring"]
    tls = cfg["tls_enabled"]
    config = root / "config"
    prometheus = config / "prometheus"
    prometheus.mkdir(parents=True, exist_ok=True)
    job = {"job_name": "rabbitmq", "scheme": "https" if tls else "http",
           "static_configs": [{"targets": monitoring["targets"], "labels": {"cluster": cfg["domain"]}}]}
    if tls:
        (prometheus / "ca.pem").write_text(ca)
        (prometheus / "ca.pem").chmod(0o644)
        job["tls_config"] = {"ca_file": "/etc/prometheus/ca.pem", "min_version": "TLS12"}
    write_yaml(prometheus / "prometheus.yml", {
        "global": {"scrape_interval": "15s", "evaluation_interval": "15s"},
        "rule_files": ["/etc/rmq-alerts.yml"],
        "storage": {"tsdb": {"retention": {"time": "15d", "size": "20GB"}}},
        "scrape_configs": [job],
    })
    provisioning = config / "provisioning"
    write_yaml(provisioning / "datasources/rabbitmq.yml", {
        "apiVersion": 1, "datasources": [{"name": "RabbitMQ Prometheus", "uid": "rmq-prometheus",
            "type": "prometheus", "access": "proxy", "url": "http://prometheus:9090",
            "isDefault": True, "editable": False, "jsonData": {"timeInterval": "15s"}}]})
    write_yaml(provisioning / "dashboards/rabbitmq.yml", {
        "apiVersion": 1, "providers": [{"name": "RabbitMQ", "type": "file",
            "options": {"path": "/etc/rmq-dashboards"}}]})
    with tempfile.NamedTemporaryFile(mode="w", dir=config, delete=False) as secret:
        secret.write(password)
        os.fchown(secret.fileno(), 472, 472)
        os.fchmod(secret.fileno(), 0o400)
    Path(secret.name).replace(config / "admin-password")
    (root / ".env").write_text(f"PROMETHEUS_PORT={monitoring['prometheus_port']}\nGRAFANA_PORT={monitoring['grafana_port']}\n")


if __name__ == "__main__":
    import boto3
    node = json.loads(Path("/opt/rmq/node.json").read_text())
    api = boto3.client("secretsmanager", region_name=node["region"])
    smoke = json.loads(api.get_secret_value(SecretId=node["secret"])["SecretString"])
    admin = json.loads(api.get_secret_value(SecretId=node["monitoring"]["grafana_secret"])["SecretString"])
    configure(Path(__file__).resolve().parent, node, smoke["ca"], admin["password"])
