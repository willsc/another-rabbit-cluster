#!/usr/bin/env python3
"""Issue and stage one new TLS identity under the existing cluster CA."""
import argparse
import json
import subprocess

from initialize import aws, issue

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("node", choices=[f"rmq-{i}" for i in range(1, 6)])
args = parser.parse_args()
outputs = json.loads(subprocess.check_output(["terraform", "output", "-json"], text=True))
broker = outputs["brokers"]["value"][args.node]
arn = broker["secret_arn"]
authority = json.loads(aws(outputs["signing_secret_arn"]["value"], "get-secret-value")["SecretString"])
material = json.loads(aws(arn, "get-secret-value")["SecretString"])
if material["ca"] != authority["ca"]:
    raise SystemExit("The broker and authority reference different CAs")
fqdn = broker["address"]
domain = fqdn.split(".", 1)[1]
material["cert"], material["key"] = issue(fqdn, authority, [fqdn, "ui." + domain, "amqp." + domain, "localhost"])
aws(arn, "put-secret-value", "--secret-string", "file:///dev/stdin", payload=json.dumps(material))
print(f"Staged a new TLS certificate for {fqdn}. Roll this broker using the maintenance procedure.")
