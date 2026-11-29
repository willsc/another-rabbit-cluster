#!/usr/bin/python3
"""Verify cluster membership and an acknowledged persistent AMQP round trip."""
import argparse
import base64
import json
import ssl
import time
import uuid
from pathlib import Path
from urllib.request import Request, urlopen


def check(domain, account, expected, tls_enabled=True, amqp_port=None, ui_port=None):
    import pika
    context = ssl.create_default_context(cadata=account["ca"]) if tls_enabled else None
    scheme = "https" if tls_enabled else "http"
    amqp_port = amqp_port or (5671 if tls_enabled else 5672)
    ui_port = ui_port or (443 if tls_enabled else 80)
    auth = base64.b64encode(f"{account['username']}:{account['password']}".encode()).decode()
    def api(path):
        request = Request(f"{scheme}://ui.{domain}:{ui_port}/api/{path}", headers={"Authorization": "Basic " + auth})
        with urlopen(request, context=context, timeout=10) as reply:
            return json.load(reply)
    nodes = api("nodes")
    running = {n["name"] for n in nodes if n["running"]}
    wanted = {f"rabbit@rmq-{i}.{domain}" for i in range(1, expected + 1)}
    if running != wanted or len(nodes) != expected:
        raise RuntimeError(f"Expected {sorted(wanted)}, found running {sorted(running)}")
    print(f"Management {scheme.upper()} verified {len(running)} running brokers.")
    host = "amqp." + domain
    connection = pika.BlockingConnection(pika.ConnectionParameters(
        host=host, port=amqp_port, virtual_host="smoke", socket_timeout=10, blocked_connection_timeout=15,
        credentials=pika.PlainCredentials(account["username"], account["password"]),
        ssl_options=pika.SSLOptions(context, host) if tls_enabled else None))
    try:
        channel = connection.channel()
        name = "probe." + uuid.uuid4().hex
        payload = uuid.uuid4().bytes
        channel.queue_declare(queue=name, durable=True,
                              arguments={"x-queue-type": "quorum", "x-expires": 600000})
        try:
            for _ in range(20):
                info = api("queues/smoke/" + name)
                if info["type"] == "quorum" and set(info["members"]) == wanted:
                    break
                time.sleep(1)
            else:
                raise RuntimeError("Test quorum queue did not acquire a replica on every configured broker")
            channel.confirm_delivery()
            channel.basic_publish(exchange="", routing_key=name, body=payload, mandatory=True,
                                  properties=pika.BasicProperties(delivery_mode=2))
            method, _, received = channel.basic_get(name, auto_ack=False)
            if not method or received != payload:
                raise RuntimeError("Message round trip failed")
            channel.basic_ack(method.delivery_tag)
        finally:
            if channel.is_open:
                channel.queue_delete(queue=name)
    finally:
        if connection.is_open:
            connection.close()
    print("Quorum queue publish confirmed, payload verified and delivery acknowledged on the configured listener.")


if __name__ == "__main__":
    import boto3
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nodes", type=int, choices=[3, 5], required=True)
    args = parser.parse_args()
    cfg = json.loads(Path("/opt/rmq/node.json").read_text())
    value = boto3.client("secretsmanager", region_name=cfg["region"]).get_secret_value(SecretId=cfg["secret"])
    check(cfg["domain"], json.loads(value["SecretString"]), args.nodes, cfg.get("tls_enabled", True),
          cfg.get("client_amqp_port"), cfg.get("client_ui_port"))
