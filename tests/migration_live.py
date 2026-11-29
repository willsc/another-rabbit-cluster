"""Run inside the disposable integration network with the old and new brokers online."""
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time

import pika
from migrate import Cluster, segment
from relay import listen

suite = Path("/suite")
secrets = json.loads((suite / "migration-test.json").read_text())
vhost = "orders/test"
queue = "orders + failures"
config = {}
for side in ("blue", "green"):
    host = "rmq-1." + ("blue.internal" if side == "blue" else "verify.internal")
    tls = secrets["tls"][side]
    url = f"https://{host}:15671" if tls else f"http://{host}:15672"
    config[side] = dict(management=url, tls_enabled=tls, ca_file=f"/suite/{side}.pem",
                        api_user="admin", amqp_host=host, shovel_user="admin", vhost=vhost)
    if secrets["prefixed"]:
        # Blue and green management NLBs have distinct addresses in EC2.
        # Use two loopback-independent container ports for this shared test relay.
        public_ui = int("1" + ("443" if tls else "80"))
        if side == "green" and secrets["tls"]["blue"] == tls:
            public_ui = 8443 if tls else 8080
        threading.Thread(target=listen, args=(public_ui, (host, 15671 if tls else 15672)), daemon=True).start()
        config[side]["management"] = f"{'https' if tls else 'http'}://ui.{host.split('.', 1)[1]}:{public_ui}"
        if side == "blue":
            public_amqp = 15671 if tls else 15672
            threading.Thread(target=listen, args=(public_amqp, (host, 5671 if tls else 5672)), daemon=True).start()
            config[side].update(amqp_host="amqp.blue.internal", amqp_port=public_amqp)
    os.environ[side.upper() + "_API_PASSWORD"] = secrets[side]
    os.environ[side.upper() + "_SHOVEL_PASSWORD"] = secrets[side]
    cluster = Cluster(config[side], side.upper())
    for attempt in range(60):
        try:
            cluster.api("GET", "overview")
            break
        except (OSError, ValueError):
            if attempt == 59:
                raise
            time.sleep(1)
    cluster.api("PUT", "vhosts/" + segment(vhost), {})
    cluster.api("PUT", "permissions/" + segment(vhost) + "/admin",
                {"configure": ".*", "read": ".*", "write": ".*"})


def connect(side):
    s = config[side]
    tls = ssl.create_default_context(cafile=s["ca_file"]) if s["tls_enabled"] else None
    return pika.BlockingConnection(pika.ConnectionParameters(host=s["amqp_host"], port=s.get("amqp_port", 5671 if tls else 5672),
        virtual_host=vhost, credentials=pika.PlainCredentials("admin", secrets[side]),
        ssl_options=pika.SSLOptions(tls, s["amqp_host"]) if tls else None))


messages = [b"order-1", b"order-2", b"order-3"]
with connect("blue") as conn:
    ch = conn.channel()
    ch.queue_declare(queue, durable=True, arguments={"x-queue-type": "classic"})
    ch.exchange_declare("incoming", "direct", durable=True)
    ch.queue_bind(queue, "incoming", "order")
    ch.confirm_delivery()
    for body in messages:
        ch.basic_publish("incoming", "order", body, properties=pika.BasicProperties(message_id=body.decode(),
                         delivery_mode=2, headers={"test": True}), mandatory=True)

with tempfile.TemporaryDirectory() as work:
    config_path, plan = Path(work) / "config.json", Path(work) / "plan.json"
    config_path.write_text(json.dumps(config))
    command = [sys.executable, "/suite/migrate.py", "--config", str(config_path)]
    def run(*args):
        subprocess.run(command + list(args), check=True)

    run("prepare", "--classic-to-quorum", str(plan))
    # Use the same caller and child-module layout as a checkout.
    cutover = Path(work) / "migration"
    cutover.mkdir()
    shutil.copy(suite / "migrate.py", cutover)
    shutil.copy(suite / "main.tf", cutover)
    tfroot = Path(work) / "examples/migration"
    tfroot.mkdir(parents=True)
    shutil.copy(suite / "caller.tf", tfroot / "main.tf")
    os.environ.update(TF_VAR_config_file=str(config_path), TF_VAR_plan_file=str(plan), CHECKPOINT_DISABLE="1")
    def tf(*args):
        subprocess.run(["terraform", "-chdir=" + str(tfroot), *args], check=True)
    tf("init", "-input=false", "-no-color")
    tf("apply", "-input=false", "-auto-approve", "-no-color")
    run("import", str(plan))  # Check that a retried schema import is safe.
    blue = Cluster(config["blue"], "BLUE")
    green = Cluster(config["green"], "GREEN")
    for _ in range(30):
        if blue.queue(queue).get("messages_ready") == 3 and len(green.queue(queue).get("online", [])) == 3:
            break
        time.sleep(1)
    os.environ["TF_VAR_queue_baselines"] = json.dumps({queue: 3})
    tf("apply", "-input=false", "-auto-approve", "-no-color")
    tf("plan", "-input=false", "-detailed-exitcode", "-no-color")
    run("verify", queue, "--expected", "3")
    with connect("green") as conn:
        ch = conn.channel()
        for expected in messages:
            method, props, body = ch.basic_get(queue)
            assert method and body == expected and props.message_id == body.decode() and props.headers["test"]
            ch.basic_ack(method.delivery_tag)
    print("Migrated a classic queue into a replicated quorum queue; validated bindings, counts, bodies and IDs.")
