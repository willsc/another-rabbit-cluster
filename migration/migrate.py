#!/usr/bin/env python3
"""Migrate one application vhost between independent RabbitMQ clusters."""
import argparse
import copy
import getpass
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import sys
import time
from base64 import b64encode
from urllib.parse import quote, urlencode, urlsplit


def segment(value):
    return quote(value, safe="")


def password(name):
    return os.environ.get(name) or getpass.getpass(f"{name}: ")


def load_json(path, digest_env):
    data = path.read_bytes()
    digest = os.environ.get(digest_env)
    if digest and hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"{path} changed since the Terraform plan; review and re-plan")
    return json.loads(data)


class Cluster:
    def __init__(self, settings, label):
        self.settings = settings
        self.label = label
        self.vhost = settings["vhost"]
        self.tls_enabled = settings.get("tls_enabled", True)
        if not isinstance(self.tls_enabled, bool):
            raise ValueError(f"{label} tls_enabled must be a JSON boolean")
        scheme = "https" if self.tls_enabled else "http"
        endpoint = urlsplit(settings["management"])
        if (endpoint.scheme != scheme or not endpoint.hostname or endpoint.username is not None
                or endpoint.path not in {"", "/"} or endpoint.query or endpoint.fragment):
            raise ValueError(f"{label} management must be a {scheme} origin without credentials, query or path")
        self.host, self.port = endpoint.hostname, endpoint.port or (443 if self.tls_enabled else 80)
        self.amqp_port = settings.get("amqp_port", 5671 if self.tls_enabled else 5672)
        if self.tls_enabled:
            self.tls = ssl.create_default_context(cafile=settings.get("ca_file") or None)
            self.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        login = settings["api_user"] + ":" + password(label + "_API_PASSWORD")
        self.auth = "Basic " + b64encode(login.encode()).decode()

    def api(self, method, path, body=None, missing_ok=False):
        if self.tls_enabled:
            conn = http.client.HTTPSConnection(self.host, self.port, context=self.tls, timeout=60)
        else:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=60)
        try:
            conn.request(method, "/api/" + path, json.dumps(body) if body is not None else None,
                         {"Authorization": self.auth, "Content-Type": "application/json"})
            response = conn.getresponse()
            if missing_ok and response.status == 404:
                return None
            if not 200 <= response.status < 300:
                # Some API errors echo request bodies, which can include Shovel credentials.
                raise ValueError(f"{self.label} {method} {path}: HTTP {response.status}")
            data = response.read()
            return json.loads(data) if data else None
        finally:
            conn.close()

    def definitions(self):
        return self.api("GET", "definitions/" + segment(self.vhost))

    def queue(self, name):
        return self.api("GET", f"queues/{segment(self.vhost)}/{segment(name)}")

    def queue_stats(self, name):
        # Freshly declared queues can report their topology before their first stats sample.
        for attempt in range(11):
            queue = self.queue(name)
            if all(isinstance(queue.get(key), int) for key in ("messages_ready", "messages_unacknowledged", "consumers")):
                return queue
            if attempt < 10:
                time.sleep(2)
        raise ValueError(f"{self.label} queue statistics unavailable for {name!r}. Enable management metrics and retry.")


SECTIONS = ("queues", "exchanges", "bindings", "policies")
OLD_QUEUE_ARGS = {"x-queue-mode", "x-queue-master-locator", "x-queue-version"}
OLD_POLICY_KEYS = {"queue-mode", "queue-master-locator", "queue-version"}


def topology(export, classic_to_quorum=False):
    result = {name: copy.deepcopy(export[name]) for name in SECTIONS}
    for rows in result.values():
        for row in rows:
            row.pop("vhost", None)
    for q in result["queues"]:
        args = q.setdefault("arguments", {})
        kind = q.get("type") or args.get("x-queue-type", "classic")
        if (kind not in {"classic", "quorum"} or not q["durable"] or q.get("exclusive")
                or q["auto_delete"] or q["name"].startswith("amq.")):
            raise ValueError(f"Plan a separate migration for temporary, reserved or stream queue {q['name']!r}")
        if classic_to_quorum and kind == "classic":
            if "x-max-priority" in args:
                raise ValueError(f"Review priority semantics for {q['name']!r} before conversion")
            kind = "quorum"
            for key in OLD_QUEUE_ARGS:
                args.pop(key, None)
        if OLD_QUEUE_ARGS.intersection(args):
            raise ValueError(f"Review legacy arguments on {q['name']!r}")
        q["type"] = args["x-queue-type"] = kind
    policies = []
    for policy in result["policies"]:
        definition = policy["definition"]
        for key in list(definition):
            if key.startswith("ha-") or key in OLD_POLICY_KEYS:
                if not classic_to_quorum:
                    raise ValueError(f"Legacy policy {policy['name']!r} needs review or --classic-to-quorum")
                del definition[key]
            elif key.startswith("federation-"):
                raise ValueError(f"Review external federation policy {policy['name']!r} separately")
        if definition:
            policies.append(policy)
    result["policies"] = policies
    return result


def objects(rows):
    return {json.dumps(row, sort_keys=True) for row in rows}


def apply_topology(green, desired):
    if set(desired) != set(SECTIONS):
        raise ValueError("The plan must contain only vhost queues, exchanges, bindings and policies")
    existing = topology(green.definitions())
    for section in SECTIONS:
        if objects(existing[section]) - objects(desired[section]):
            raise ValueError(f"Target has additional or conflicting {section}. Inspect the vhost before retrying.")
    green.api("POST", "definitions/" + segment(green.vhost), desired)
    after = topology(green.definitions())
    if any(objects(after[k]) != objects(desired[k]) for k in SECTIONS):
        raise ValueError("Imported topology differs from the plan. Inspect the target before moving messages.")


def shovel_uri(host, port, vhost, user, secret, ca):
    if not re.fullmatch(r"[A-Za-z0-9.-]+", host) or not 1 <= port <= 65535:
        raise ValueError("Use a DNS hostname and valid AMQP listener port")
    address = f"{segment(user)}:{segment(secret)}@{host}:{port}/{segment(vhost)}"
    if ca is None:
        return f"amqp://{address}"
    query = urlencode({"verify": "verify_peer", "server_name_indication": host, "cacertfile": ca})
    return f"amqps://{address}?{query}"


class ActiveShovel(ValueError):
    pass


class UnsettledCounts(ValueError):
    pass


def backlog(blue, green, name, expected, start):
    if expected < 0:
        raise ValueError("Expected message count must be non-negative")
    qblue, qgreen = blue.queue_stats(name), green.queue_stats(name)
    for q in (qblue, qgreen):
        if (not q["durable"] or q["auto_delete"] or q.get("exclusive")
                or q.get("type", "classic") not in {"quorum", "classic"}):
            raise ValueError("Backlog transfer requires named durable classic or quorum queues")
    if qgreen["type"] != "quorum":
        raise ValueError("Use a replicated quorum queue on the destination for backlog transfer")
    label = "migration-" + hashlib.sha256(name.encode()).hexdigest()[:24]
    path = f"parameters/shovel/{segment(green.vhost)}/{label}"
    if green.api("GET", path, missing_ok=True) is not None:
        raise ActiveShovel(f"{label} is still configured. Check Shovel Status on green.")
    src, dst = qblue["messages_ready"], qgreen["messages_ready"]
    print(f"{name!r}: blue ready={src}, green ready={dst}, expected total={expected}")
    if any(q["messages_unacknowledged"] or q["consumers"] for q in (qblue, qgreen)):
        raise UnsettledCounts("Wait for consumers to disconnect and unacknowledged deliveries to settle on both sides")
    if src + dst != expected:
        raise UnsettledCounts("Message totals differ from the frozen baseline. Reconcile before continuing.")
    if not src:
        return
    if not start:
        raise UnsettledCounts("Messages remain on blue")
    limits = {"message-ttl", "expires", "max-length", "max-length-bytes"}
    for q in (qblue, qgreen):
        active = set(q.get("effective_policy_definition") or {})
        active.update(key.removeprefix("x-") for key in q["arguments"])
        if active & limits:
            raise ValueError("Queue expiry or length limits require a workload-specific drain")
    if len(qgreen.get("online", [])) < 3 or set(qgreen["online"]) != set(qgreen["members"]):
        raise ValueError("Wait for at least three target replicas and all queue members online")
    source = shovel_uri(blue.settings["amqp_host"], blue.amqp_port,
                        blue.vhost, blue.settings["shovel_user"], password("BLUE_SHOVEL_PASSWORD"),
                        "/etc/rabbitmq/tls/source-ca.pem" if blue.tls_enabled else None)
    destination = shovel_uri("localhost", green.amqp_port, green.vhost, green.settings["shovel_user"],
                             password("GREEN_SHOVEL_PASSWORD"), "/etc/rabbitmq/tls/ca.pem" if green.tls_enabled else None)
    value = {"src-protocol": "amqp091", "src-uri": source, "src-queue": name, "src-predeclared": True,
             "dest-protocol": "amqp091", "dest-uri": destination, "dest-queue": name, "dest-predeclared": True,
             "ack-mode": "on-confirm", "src-prefetch-count": 100, "src-delete-after": src,
             "dest-publish-properties": {"delivery_mode": 2}}
    green.api("PUT", path, {"value": value})
    print(f"Started {label} for {src} messages. Keep applications paused until verify succeeds.")


def transfer(blue, green, queue, expected, timeout):
    try:
        backlog(blue, green, queue, expected, start=True)
    except ActiveShovel:
        print("Following the existing transfer.")
    deadline = time.monotonic() + timeout
    while True:
        try:
            backlog(blue, green, queue, expected, start=False)
            return
        except (ActiveShovel, UnsettledCounts) as exc:
            if time.monotonic() >= deadline:
                raise ValueError(f"Verification timed out. {exc}") from exc
            time.sleep(5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True)
    commands = parser.add_subparsers(dest="action", required=True)
    prepare = commands.add_parser("prepare", help="export a reviewable topology plan")
    prepare.add_argument("--classic-to-quorum", action="store_true")
    prepare.add_argument("plan", type=Path)
    commands.add_parser("import", help="apply and verify a reviewed plan on green").add_argument("plan", type=Path)
    for action in ("start", "verify", "transfer"):
        sub = commands.add_parser(action, help="start or verify one frozen queue transfer")
        sub.add_argument("queue")
        sub.add_argument("--expected", type=int, required=True, help="ready count before any transfer to the empty target")
        if action == "transfer":
            sub.add_argument("--timeout", type=int, default=1800, help="seconds to wait for confirmed completion")
            sub.add_argument("--plan", type=Path, required=True, help="reviewed plan naming both clusters and the queue")
    args = parser.parse_args()
    cfg = load_json(args.config, "RMQ_CONFIG_SHA256")
    blue, green = (Cluster(cfg[k], k.upper()) for k in ("blue", "green"))
    nodes = [sorted(n["name"] for n in c.api("GET", "nodes")) for c in (blue, green)]
    if not all(nodes) or set(nodes[0]).intersection(nodes[1]):
        raise ValueError("Blue and green must report disjoint, nonempty cluster node identities")
    scope = {"blue_nodes": nodes[0], "green_nodes": nodes[1], "blue_vhost": blue.vhost, "green_vhost": green.vhost}
    if args.action == "prepare":
        raw = blue.definitions()
        if raw.get("parameters"):
            print("Source runtime parameters are excluded. Review federation, shovels and other plugins separately.")
        plan = {"scope": scope, "definitions": topology(raw, args.classic_to_quorum)}
        with open(args.plan, "x", opener=private_file) as out:
            json.dump(plan, out, indent=2)
            out.write("\n")
        print("Review the plan, source policies and application declaration compatibility before import.")
    elif args.action == "import":
        plan = load_json(args.plan, "RMQ_PLAN_SHA256")
        if scope != plan["scope"]:
            raise ValueError("Cluster membership or vhost differs from the reviewed plan")
        apply_topology(green, plan["definitions"])
        print("Target topology matches the plan.")
    elif args.action == "transfer":
        plan = load_json(args.plan, "RMQ_PLAN_SHA256")
        if scope != plan["scope"] or args.queue not in {q["name"] for q in plan["definitions"]["queues"]}:
            raise ValueError("Queue or cluster identity differs from the reviewed plan")
        transfer(blue, green, args.queue, args.expected, args.timeout)
    else:
        backlog(blue, green, args.queue, args.expected, args.action == "start")


def private_file(path, flags):
    return os.open(path, flags, 0o600)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, http.client.HTTPException) as exc:
        sys.exit(f"Migration stopped: {exc}")
