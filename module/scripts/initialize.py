"""Populate initially empty AWS secrets. Never send secret contents to stdout or argv."""
import base64
import datetime as dt
import hashlib
import json
import os
import secrets
import subprocess
import time

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


def issue(common_name, authority=None, names=()):
    key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    now = dt.datetime.now(dt.timezone.utc)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    if authority:
        issuer_key = serialization.load_pem_private_key(authority["key"].encode(), password=None)
        issuer = x509.load_pem_x509_certificate(authority["ca"].encode()).subject
    else:
        issuer_key, issuer = key, subject
    builder = (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(now - dt.timedelta(minutes=5))
               .not_valid_after(now + dt.timedelta(days=365 if authority else 3650))
               .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), False)
               .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(issuer_key.public_key()), False)
               .add_extension(x509.BasicConstraints(ca=not authority, path_length=None if authority else 0), True)
               .add_extension(x509.KeyUsage(True, False, bool(authority), False, False,
                                            not authority, not authority, False, False), True))
    if authority:
        builder = (builder.add_extension(x509.SubjectAlternativeName([x509.DNSName(n) for n in names]), False)
                   .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH,
                                                         ExtendedKeyUsageOID.CLIENT_AUTH]), False))
    pem = builder.sign(issuer_key, hashes.SHA256()).public_bytes(serialization.Encoding.PEM)
    return pem.decode(), key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                          serialization.NoEncryption()).decode()


def create_authority(domain):
    cert, key = issue(domain + " RabbitMQ CA")
    return {"ca": cert, "key": key, "cookie": secrets.token_hex(32), "health_password": secrets.token_urlsafe(32)}


def user(name, password, tags):
    salt = secrets.token_bytes(4)
    digest = base64.b64encode(salt + hashlib.sha256(salt + password.encode()).digest()).decode()
    return {"name": name, "password_hash": digest, "hashing_algorithm": "rabbit_password_hashing_sha256", "tags": tags}


def broker_material(node, domain, authority, admin, test):
    fqdn = f"{node}.{domain}"
    cert, key = issue(fqdn, authority, [fqdn, "ui." + domain, "amqp." + domain, "localhost"])
    def perm(name, vhost, configure, write, read):
        return dict(user=name, vhost=vhost, configure=configure, write=write, read=read)
    probe = r"^probe\."
    definitions = {
        "users": [user("admin", admin["password"], ["administrator"]),
                  user("probe", test["password"], ["monitoring"]),
                  user("health", authority["health_password"], ["monitoring"])],
        "vhosts": [{"name": v, "default_queue_type": "quorum"} for v in ["/", "smoke"]],
        "permissions": [perm("admin", v, ".*", ".*", ".*") for v in ["/", "smoke"]] +
                       [perm("probe", "smoke", probe, r"^(amq\.default$|probe\.)", probe)]
    }
    return dict(ca=authority["ca"], cert=cert, key=key, cookie=authority["cookie"],
                health_password=authority["health_password"], definitions=definitions)


def aws(arn, action, *args, payload=None):
    command = ["aws", "secretsmanager", action, "--region", arn.split(":")[3],
               "--secret-id", arn, "--output", "json", "--no-cli-pager", *args]
    result = subprocess.run(command, input=payload, capture_output=True, text=True)
    if result.returncode:
        # AWS validation messages can include request fields.
        raise RuntimeError(f"{action} failed for {arn}; verify AWS credentials, region and secret permissions")
    return json.loads(result.stdout)


def existing_or_create(arn, factory):
    for _ in range(5):
        if aws(arn, "list-secret-version-ids").get("Versions"):
            return json.loads(aws(arn, "get-secret-value")["SecretString"])
        value = factory()
        token = hashlib.sha256(("initialize-v1/" + arn).encode()).hexdigest()
        try:
            aws(arn, "put-secret-value", "--client-request-token", token,
                "--secret-string", "file:///dev/stdin", payload=json.dumps(value))
            return value
        except RuntimeError:
            time.sleep(2)
    raise RuntimeError(f"Could not initialize {arn}")


def main():
    arns = json.loads(os.environ["RMQ_SECRET_ARNS"])
    domain = os.environ["RMQ_DOMAIN"]
    # Ensure local CLI credentials target the same account as the provider.
    expected = arns["authority"].split(":")[4]
    who = subprocess.check_output(["aws", "sts", "get-caller-identity", "--region", arns["authority"].split(":")[3],
                                   "--query", "Account", "--output", "text"], text=True).strip()
    if who != expected:
        raise SystemExit("AWS CLI credentials and Terraform provider account differ")
    authority = existing_or_create(arns["authority"], lambda: create_authority(domain))
    accounts = {}
    for role, login in [("admin", "admin"), ("test", "probe")]:
        accounts[role] = existing_or_create(arns[role], lambda: {
            "username": login, "password": secrets.token_urlsafe(32), "ca": authority["ca"]})
    existing_or_create(arns["grafana"], lambda: {"username": "admin", "password": secrets.token_urlsafe(32)})
    if "prometheus" in arns:
        existing_or_create(arns["prometheus"], lambda: {"username": "prometheus", "password": secrets.token_urlsafe(32)})
    for node in sorted(arns.keys() - {"authority", "admin", "test", "grafana", "prometheus"}):
        existing_or_create(arns[node], lambda: broker_material(node, domain, authority, accounts["admin"], accounts["test"]))


if __name__ == "__main__":
    main()
