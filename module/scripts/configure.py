"""Install a broker's own TLS identity and bootstrap definitions in private files."""
import json
import os
from pathlib import Path


TLS_LISTENERS = """listeners.tcp = none
listeners.ssl.default = 5671
ssl_options.cacertfile = /etc/rabbitmq/tls/ca.pem
ssl_options.certfile = /etc/rabbitmq/tls/cert.pem
ssl_options.keyfile = /etc/rabbitmq/tls/key.pem
ssl_options.versions.1 = tlsv1.3
ssl_options.versions.2 = tlsv1.2
management.ssl.port = 15671
management.ssl.cacertfile = /etc/rabbitmq/tls/ca.pem
management.ssl.certfile = /etc/rabbitmq/tls/cert.pem
management.ssl.keyfile = /etc/rabbitmq/tls/key.pem
management.ssl.versions.1 = tlsv1.3
management.ssl.versions.2 = tlsv1.2
prometheus.tcp.listener = none
prometheus.ssl.port = 15691
prometheus.ssl.cacertfile = /etc/rabbitmq/tls/ca.pem
prometheus.ssl.certfile = /etc/rabbitmq/tls/cert.pem
prometheus.ssl.keyfile = /etc/rabbitmq/tls/key.pem
prometheus.ssl.versions.1 = tlsv1.3
prometheus.ssl.versions.2 = tlsv1.2"""


def owned(path, text, mode=0o440):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text)
    os.chown(tmp, 999, 999)
    tmp.chmod(mode)
    tmp.replace(path)


def configure(cfg, material, config, data):
    os.umask(0o077)
    config.mkdir(parents=True, exist_ok=True)
    tls = config / "tls"
    tls.mkdir(exist_ok=True)
    for directory in [config, tls]:
        os.chown(directory, 0, 999)
        directory.chmod(0o750)
    tls_enabled = cfg.get("tls_enabled", True)
    listeners = TLS_LISTENERS if tls_enabled else "listeners.tcp.default = 5672\nmanagement.tcp.port = 15672\nprometheus.tcp.port = 15692"
    for k in ["ca", "cert", "key"]:
        path = tls / (k + ".pem")
        if tls_enabled:
            owned(path, material[k])
        else:
            path.unlink(missing_ok=True)
    cookie = data / ".erlang.cookie"
    if cookie.exists() and cookie.read_text().strip() != material["cookie"]:
        raise RuntimeError("Stored cookie differs from Secrets Manager; refusing to overwrite it")
    owned(cookie, material["cookie"] + "\n", 0o400)
    if tls_enabled:
        owned(config / "distribution.conf", Path(__file__).with_name("distribution.conf").read_text())
    else:
        (config / "distribution.conf").unlink(missing_ok=True)
    source_ca = tls / "source-ca.pem"
    if cfg.get("source_ca"):
        owned(source_ca, cfg["source_ca"].strip() + "\n")
    else:
        # Resolve inside the broker container, whose distro provides this trust store.
        source_ca.unlink(missing_ok=True)
        source_ca.symlink_to("/etc/ssl/certs/ca-certificates.crt")
    owned(config / "enabled_plugins", "[rabbitmq_management,rabbitmq_prometheus,rabbitmq_shovel,rabbitmq_shovel_management].\n")
    seed = f"rmq-1.{cfg['domain']}"
    definitions_config = ""
    if cfg["host"] == "rmq-1":
        owned(config / "definitions.json", json.dumps(material["definitions"]))
        definitions_config = ("definitions.import_backend = local_filesystem\n"
                              "definitions.local.path = /etc/rabbitmq/definitions.json\n"
                              "definitions.skip_if_unchanged = true\n")
    owned(config / "rabbitmq.conf", f"""
{listeners}
cluster_formation.peer_discovery_backend = classic_config
cluster_formation.classic_config.nodes.1 = rabbit@{seed}
cluster_formation.discovery_retry_limit = unlimited
cluster_formation.discovery_retry_interval = 3000
{definitions_config}default_queue_type = quorum
quorum_queue.initial_cluster_size = {cfg['node_count']}
quorum_queue.continuous_membership_reconciliation.enabled = true
quorum_queue.continuous_membership_reconciliation.target_group_size = {cfg['node_count']}
disk_free_limit.absolute = 5GB
vm_memory_high_watermark.relative = 0.55
log.console = true
log.file = false
""".lstrip())
    env = dict(RABBITMQ_NODENAME=f"rabbit@{cfg['host']}.{cfg['domain']}", RABBITMQ_USE_LONGNAME="true")
    if tls_enabled:
        for option in ["RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS", "RABBITMQ_CTL_ERL_ARGS"]:
            env[option] = "-proto_dist inet_tls -ssl_dist_optfile /etc/rabbitmq/distribution.conf"
    owned(config / "runtime.env", "".join(f"{k}={v}\n" for k, v in env.items()))
    # The readiness process runs on the host and uses a monitoring-only identity.
    probe = config.parent / "health.json"
    probe.write_text(json.dumps({"password": material["health_password"]}))
    probe.chmod(0o600)


if __name__ == "__main__":
    import boto3
    cfg = json.loads(Path("/opt/rmq/node.json").read_text())
    secret = boto3.client("secretsmanager", region_name=cfg["region"]).get_secret_value(SecretId=cfg["secret"])
    configure(cfg, json.loads(secret["SecretString"]), Path("/opt/rmq/config"), Path("/srv/rabbitmq"))
