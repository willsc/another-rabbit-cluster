#!/usr/bin/env python3
"""Issue and stage one new TLS identity under the existing cluster CA."""
import argparse
import json
import subprocess

from initialize import aws, ensure_public_certificate, issue

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("node", choices=[f"rmq-{i}" for i in range(1, 6)] + ["public"],
                    help="broker name, or public for the self-signed public endpoint certificate")
args = parser.parse_args()
outputs = json.loads(subprocess.check_output(["terraform", "output", "-json"], text=True))
authority = json.loads(aws(outputs["signing_secret_arn"]["value"], "get-secret-value")["SecretString"])
if args.node == "public":
    public = (outputs.get("public_endpoints") or {}).get("value")
    if not public or public.get("certificate_source") != "self_signed":
        raise SystemExit("The public endpoints do not use a self-signed certificate. "
                         "ACM renews acm certificates. Reimport imported certificates into the same ARN.")
    arns = public["certificate_secret_arns"]
    renewed = ensure_public_certificate(arns["private"], arns["public"], public["hostname"], authority, renew=True)
    if renewed["certificate_arn"] == public["certificate_arn"]:
        print(f"Reimported a new certificate for {public['hostname']} into {renewed['certificate_arn']}. "
              "The public listeners now present it.")
    else:
        print(f"The previous ACM certificate was missing, so the renewal was imported as {renewed['certificate_arn']}. "
              "Review and apply a Terraform plan to move the public listeners to it.")
    raise SystemExit(0)
broker = outputs["brokers"]["value"][args.node]
arn = broker["secret_arn"]
material = json.loads(aws(arn, "get-secret-value")["SecretString"])
if material["ca"] != authority["ca"]:
    raise SystemExit("The broker and authority reference different CAs")
fqdn = broker["address"]
domain = fqdn.split(".", 1)[1]
material["cert"], material["key"] = issue(fqdn, authority, [fqdn, "ui." + domain, "amqp." + domain, "localhost"])
aws(arn, "put-secret-value", "--secret-string", "file:///dev/stdin", payload=json.dumps(material))
print(f"Staged a new TLS certificate for {fqdn}. Roll this broker using the maintenance procedure.")
