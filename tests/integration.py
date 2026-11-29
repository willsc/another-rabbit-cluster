"""Exercise the deployed RabbitMQ config on an isolated Docker network (no AWS calls)."""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

REPO = Path(__file__).resolve().parents[1]
SCRIPTS = REPO / "module" / "scripts"
sys.path.insert(0, str(SCRIPTS))
from configure import configure
from initialize import broker_material, create_authority
from monitoring_live import check_monitoring

# TCP passthrough mirrors the listener/backend port mapping of the two NLBs.
CLIENT = """
import json, sys, time, socket, threading
sys.path.insert(0, '/suite')
from smoke import check
from relay import listen
from ready import reader, healthy
account = json.load(open('/suite/account.json'))
count = int(sys.argv[1])
phase = sys.argv[2]
domain = 'verify.internal'
tls = account['tls_enabled']
amqp_backend = 5671 if tls else 5672
prefix = "1" if account["use_prefixed_ports"] else ""
amqp_port = int(prefix + str(amqp_backend))
ui_port, backend = (443, 15671) if tls else (80, 15672)
ui_port = int(prefix + str(ui_port))
for port, target in [(ui_port, ('rmq-1.'+domain,backend)), (amqp_port, (('rmq-2.' if phase == 'full' else 'rmq-1.')+domain,amqp_backend))]:
    threading.Thread(target=listen, args=(port,target), daemon=True).start()
get = reader(f'rmq-1.{domain}:{backend}', '/suite/ca.pem', 'health', account['health_password'], tls)
end = time.monotonic() + 90
last_error = None
while True:
    try:
        expected = {f'rabbit@rmq-{i}.{domain}' for i in range(1, count+1)}
        if healthy(get, expected) and sum(n['running'] for n in get('/api/nodes')) == (count if phase == 'full' else count // 2 + 1): break
    except OSError as exc:
        if str(exc) != last_error: print(str(exc), flush=True)
        last_error = str(exc)
    if time.monotonic() > end: raise RuntimeError('Cluster did not become ready')
    time.sleep(2)
import pika, ssl
if phase == 'full':
    check(domain, account, count, tls, amqp_port, ui_port)
    for port in ((5672, 15672, 15692) if tls else (5671, 15671, 15691)):
        try:
            with socket.create_connection(('rmq-1.' + domain, port), timeout=3):
                raise RuntimeError(f'Inactive listener still reachable on {port}')
        except ConnectionRefusedError:
            pass
host = 'amqp.' + domain
ctx = ssl.create_default_context(cadata=account['ca']) if tls else None
conn = pika.BlockingConnection(pika.ConnectionParameters(host=host, port=amqp_port, virtual_host='smoke',
    credentials=pika.PlainCredentials(account['username'], account['password']),
    ssl_options=pika.SSLOptions(ctx, host) if tls else None))
channel = conn.channel()
queue = 'probe.failover'
if phase == 'full':
    channel.queue_declare(queue=queue, durable=True, arguments={'x-queue-type':'quorum'})
    channel.confirm_delivery()
    channel.basic_publish('',queue,b'confirmed-before-outage',mandatory=True,properties=pika.BasicProperties(delivery_mode=2))
else:
    method, _, body = channel.basic_get(queue,auto_ack=False)
    assert method and body == b'confirmed-before-outage', 'Pre-outage message missing'
    channel.basic_ack(method.delivery_tag)
    channel.queue_delete(queue=queue)
    print(f'Confirmed message survived loss of {count // 2} broker(s).')
conn.close()
"""


def docker(*args, **kwargs):
    return subprocess.run(["docker", *map(str, args)], check=True, **kwargs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nodes", type=int, choices=[3, 5], default=3)
    parser.add_argument("--pika-wheel", type=Path, required=True)
    parser.add_argument("--client-image", default="python:3.14.8-slim-trixie")
    parser.add_argument("--no-tls", action="store_true", help="exercise a plaintext destination cluster")
    parser.add_argument("--source-no-tls", action="store_true", help="exercise a plaintext migration source")
    parser.add_argument("--prefixed-ports", action="store_true", help="exercise the 1-prefixed listener and monitoring ports")
    parser.add_argument("--public-access", action="store_true", help="test internet-facing monitoring routes with local NGINX")
    args = parser.parse_args()
    network = "rmq-check-" + uuid.uuid4().hex[:10]
    domain = "verify.internal"
    image = "rabbitmq:4.4.1-management@sha256:61f90c401a5b5ed2486771973ea92ad66046471eacab9c9149f1a6e091c91677"
    blue_image = "rabbitmq:4.3.7-management@sha256:8e913a7748f808be4ce117c3df11817935775bcd83934d4de92441a7e93e9899"
    authority = create_authority(domain)
    blue_authority = create_authority("blue.internal")
    account = {"username": "probe", "password": uuid.uuid4().hex, "ca": authority["ca"]}
    admin = {"username": "admin", "password": uuid.uuid4().hex}
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        suite = root / "suite"
        suite.mkdir()
        for module in ["smoke.py", "ready.py"]:
            shutil.copy(SCRIPTS / module, suite)
        for script in ["migration_live.py", "relay.py"]:
            shutil.copy(Path(__file__).with_name(script), suite)
        shutil.copy(REPO / "migration/migrate.py", suite)
        shutil.copy(REPO / "migration/main.tf", suite)
        shutil.copy(REPO / "examples/migration/main.tf", suite / "caller.tf")
        shutil.copy(args.pika_wheel, suite / "pika.whl")
        (suite / "client.py").write_text(CLIENT)
        (suite / "ca.pem").write_text(authority["ca"])
        (suite / "account.json").write_text(json.dumps(dict(account, health_password=authority["health_password"], tls_enabled=not args.no_tls, use_prefixed_ports=args.prefixed_ports)))
        containers = []
        docker("network", "create", network, stdout=subprocess.DEVNULL)
        try:
            def start(node, broker_domain, ca, login, broker_image, tls_enabled):
                fqdn = node + "." + broker_domain
                label = network + "-" + fqdn
                work = root / fqdn
                data = work / "data"
                data.mkdir(parents=True)
                os.chown(data, 999, 999)
                cfg = {"host": node, "domain": broker_domain, "node_count": args.nodes,
                       "source_ca": blue_authority["ca"], "tls_enabled": tls_enabled}
                configure(cfg, broker_material(node, broker_domain, ca, login, account), work / "config", data)
                docker("run", "-d", "--name", label, "--network", network, "--network-alias", fqdn,
                       "--hostname", fqdn, "--user", "999:999", "--cap-drop", "ALL",
                       "--security-opt", "no-new-privileges", "--env-file", work / "config/runtime.env",
                       "-e", "RABBITMQ_SERVER_ERL_ARGS=+S 2:2", "-e", "ERL_FLAGS=+S 2:2",
                       "-v", f"{work}/config:/etc/rabbitmq:ro", "-v", f"{data}:/var/lib/rabbitmq",
                       broker_image, stdout=subprocess.DEVNULL)
                containers.append(label)
                if node == "rmq-1":
                    # Match the fresh follower gate in broker.sh.
                    docker("exec", label, "bash", "-c",
                           "timeout 70 bash -c 'until echo >/dev/tcp/127.0.0.1/25672; do sleep 1; done' 2>/dev/null")
            for i in range(1, args.nodes + 1):
                start(f"rmq-{i}", domain, authority, admin, image, not args.no_tls)
            def client(phase):
                docker("run", "--rm", "--network", network, "--network-alias", "ui." + domain,
                       "--network-alias", "amqp." + domain, "-v", f"{suite}:/suite:ro", "-e", "PYTHONPATH=/suite/pika.whl",
                       args.client_image, "python", "/suite/client.py", args.nodes, phase)
            client("full")
            check_monitoring(root, network, domain, authority["ca"], not args.no_tls, args.prefixed_ports, args.nodes, args.public_access)
            if args.nodes == 3:
                blue_admin = {"password": uuid.uuid4().hex}
                (suite / "migration-test.json").write_text(json.dumps({"blue": blue_admin["password"], "green": admin["password"],
                                                                      "prefixed": args.prefixed_ports,
                                                                      "tls": {"blue": not args.source_no_tls, "green": not args.no_tls}}))
                (suite / "blue.pem").write_text(blue_authority["ca"])
                (suite / "green.pem").write_text(authority["ca"])
                start("rmq-1", "blue.internal", blue_authority, blue_admin, blue_image, not args.source_no_tls)
                terraform = shutil.which("terraform")
                if not terraform:
                    raise RuntimeError("Terraform is required for the migration integration test")
                docker("run", "--rm", "--network", network, "--network-alias", "amqp.blue.internal",
                       "--network-alias", "ui.blue.internal", "--network-alias", "ui.verify.internal", "-v", f"{suite}:/suite:ro",
                       "-v", f"{terraform}:/usr/local/bin/terraform:ro",
                       "-e", "PYTHONPATH=/suite/pika.whl", args.client_image, "python", "/suite/migration_live.py")
            docker("kill", *containers[1:1 + args.nodes // 2], stdout=subprocess.DEVNULL)
            client("survive")
        except BaseException:
            for label in containers:
                subprocess.run(["docker", "logs", "--tail", "35", label], check=False)
            raise
        finally:
            with concurrent.futures.ThreadPoolExecutor() as pool:
                list(pool.map(lambda c: docker("rm", "-f", c, stdout=subprocess.DEVNULL), containers))
            docker("network", "rm", network, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
