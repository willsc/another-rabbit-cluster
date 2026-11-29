import importlib.util
import json
import socket
import ssl
import sys
import tempfile
import threading
import unittest
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import serialization
from cryptography.x509.oid import ExtendedKeyUsageOID

SCRIPTS = Path(__file__).resolve().parents[1] / "module" / "scripts"
sys.path.insert(0, str(SCRIPTS))
import initialize

spec = importlib.util.spec_from_file_location("release_certificate", SCRIPTS / "release-certificate.py")
release_certificate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release_certificate)

PRIVATE = "arn:aws:secretsmanager:eu-west-1:123456789012:secret:rmq-prod/public-tls-a"
PUBLIC = "arn:aws:secretsmanager:eu-west-1:123456789012:secret:rmq-prod/public-certificate-b"


class FakeSecrets:
    """In-memory stand-in for the Secrets Manager calls made through initialize.aws."""

    def __init__(self):
        self.values, self.puts = {}, []

    def __call__(self, arn, action, *args, payload=None):
        if action == "list-secret-version-ids":
            return {"Versions": [{"VersionId": "v"}] if arn in self.values else []}
        if action == "get-secret-value":
            return {"SecretString": self.values[arn]}
        if action == "put-secret-value":
            self.values[arn] = payload
            self.puts.append(arn)
            return {}
        raise AssertionError(action)


class FakeAcm:
    """In-memory stand-in for initialize.acm that records what reaches ACM."""

    def __init__(self):
        self.certificates, self.calls, self.in_use, self.issued = {}, [], 0, 0

    def __call__(self, region, action, *args, payload=None, missing_ok=False):
        assert region == "eu-west-1"
        options = dict(zip(args[::2], args[1::2]))
        self.calls.append((action, options, payload))
        arn = options.get("--certificate-arn")
        if action == "get-certificate":
            if arn in self.certificates:
                return {"Certificate": self.certificates[arn]["certificate"]}
            return None if missing_ok else self.fail("ResourceNotFoundException")
        if action == "import-certificate":
            assert options["--private-key"] == "fileb:///dev/stdin"
            certificate = Path(options["--certificate"].removeprefix("fileb://")).read_text()
            if not arn:  # ACM never reuses an ARN.
                self.issued += 1
                arn = f"arn:aws:acm:eu-west-1:123456789012:certificate/{self.issued}"
            self.certificates[arn] = {"certificate": certificate, "key": payload,
                                      "chain": Path(options["--certificate-chain"].removeprefix("fileb://")).read_text()}
            return {"CertificateArn": arn}
        if action == "delete-certificate":
            if self.in_use:
                self.in_use -= 1
                self.fail("ResourceInUseException")
            if arn not in self.certificates:
                return None if missing_ok else self.fail("ResourceNotFoundException")
            del self.certificates[arn]
            return {}
        raise AssertionError(action)

    @staticmethod
    def fail(code):
        raise initialize.AwsError(code, code)

    def imports(self):
        return [options for action, options, _ in self.calls if action == "import-certificate"]


def handshake(chain_pem, key_pem, ca_pem, server_hostname):
    """Serve chain_pem/key_pem and connect with strict client verification trusting only ca_pem."""
    with tempfile.TemporaryDirectory() as directory:
        chain, key = Path(directory, "chain.pem"), Path(directory, "key.pem")
        chain.write_text(chain_pem)
        key.write_text(key_pem)
        server = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.load_cert_chain(chain, key)
    client = ssl.create_default_context(cadata=ca_pem)
    # Python 3.13+ enables strict RFC 5280 checks by default. Many ad hoc self-signed certificates fail them.
    client.verify_flags |= ssl.VERIFY_X509_STRICT
    left, right = socket.socketpair()

    def serve():
        try:
            with server.wrap_socket(left, server_side=True) as tls:
                tls.recv(1)
        except (ssl.SSLError, OSError):
            pass

    thread = threading.Thread(target=serve)
    thread.start()
    try:
        with client.wrap_socket(right, server_hostname=server_hostname) as tls:
            tls.sendall(b"x")
    finally:
        right.close()
        thread.join(timeout=10)


class PublicCertificateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.authority = initialize.create_authority("rmq-prod.internal")

    def setUp(self):
        self.secrets, self.acm = FakeSecrets(), FakeAcm()
        self.originals = initialize.aws, initialize.acm, release_certificate.acm
        initialize.aws, initialize.acm, release_certificate.acm = self.secrets, self.acm, self.acm

    def tearDown(self):
        initialize.aws, initialize.acm, release_certificate.acm = self.originals

    def ensure(self, hostname="rmq-prod.example.com", **kwargs):
        kwargs.setdefault("tags", {"Cluster": "rmq-prod", "Name": "rmq-prod-public"})
        return initialize.ensure_public_certificate(PRIVATE, PUBLIC, hostname, self.authority, **kwargs)

    def test_issues_a_server_certificate_for_the_public_hostname_from_the_cluster_ca(self):
        public = self.ensure()
        cert = x509.load_pem_x509_certificate(public["certificate"].encode())
        ca = x509.load_pem_x509_certificate(self.authority["ca"].encode())
        self.assertEqual(cert.issuer, ca.subject)
        self.assertEqual(cert.public_key().key_size, 2048)
        self.assertEqual(cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
                         .get_values_for_type(x509.DNSName), ["rmq-prod.example.com"])
        self.assertEqual(list(cert.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value),
                         [ExtendedKeyUsageOID.SERVER_AUTH])
        self.assertEqual(public["chain"], self.authority["ca"])

    def test_clients_trusting_the_cluster_ca_verify_the_public_hostname(self):
        self.ensure()
        material = json.loads(self.secrets.values[PRIVATE])
        handshake(material["certificate"] + material["chain"], material["key"], self.authority["ca"],
                  "rmq-prod.example.com")
        with self.assertRaises(ssl.SSLCertVerificationError):
            handshake(material["certificate"], material["key"], self.authority["ca"], "other.example.com")
        other = initialize.create_authority("other.internal")
        with self.assertRaises(ssl.SSLCertVerificationError):
            handshake(material["certificate"], material["key"], other["ca"], "rmq-prod.example.com")

    def test_imports_into_acm_and_keeps_the_key_out_of_the_public_secret(self):
        public = self.ensure()
        [first] = self.acm.imports()
        self.assertEqual(json.loads(first["--tags"]), [{"Key": "Cluster", "Value": "rmq-prod"},
                                                       {"Key": "Name", "Value": "rmq-prod-public"}])
        held = self.acm.certificates[public["certificate_arn"]]
        self.assertEqual((held["certificate"], held["chain"]), (public["certificate"], self.authority["ca"]))
        key = serialization.load_pem_private_key(held["key"].encode(), password=None)
        self.assertTrue(held["key"].startswith("-----BEGIN RSA PRIVATE KEY-----"))
        self.assertEqual(key.public_key().public_numbers(),
                         x509.load_pem_x509_certificate(public["certificate"].encode()).public_key().public_numbers())
        self.assertNotIn("PRIVATE KEY", self.secrets.values[PUBLIC])
        self.assertEqual(json.loads(self.secrets.values[PUBLIC]), public)
        self.assertEqual(json.loads(self.secrets.values[PRIVATE])["certificate_arn"], public["certificate_arn"])

    def test_reruns_change_nothing_and_repair_drift(self):
        first = self.ensure()
        puts, calls = list(self.secrets.puts), len(self.acm.imports())
        self.assertEqual(self.ensure(), first)
        self.assertEqual((self.secrets.puts, len(self.acm.imports())), (puts, calls))
        self.secrets.values[PUBLIC] = json.dumps({"certificate": "stale"})
        self.assertEqual(self.ensure(), first)
        self.assertEqual(self.secrets.puts[-1], PUBLIC)
        other = initialize.issue("rmq-prod.example.com", self.authority, ["rmq-prod.example.com"], 2048, False)[0]
        self.acm.certificates[first["certificate_arn"]]["certificate"] = other
        self.ensure()
        self.assertEqual(self.acm.imports()[-1]["--certificate-arn"], first["certificate_arn"])
        self.assertEqual(self.acm.certificates[first["certificate_arn"]]["certificate"], first["certificate"])

    def test_renewal_hostname_and_ca_changes_reimport_under_the_same_arn(self):
        first = self.ensure()
        arn = first["certificate_arn"]
        renewed = self.ensure(renew=True)
        moved = self.ensure("rmq-prod.example.net")
        self.authority = initialize.create_authority("rmq-prod.internal")
        rotated = self.ensure("rmq-prod.example.net")
        self.assertEqual({p["certificate_arn"] for p in (renewed, moved, rotated)}, {arn})
        self.assertEqual(len({p["certificate"] for p in (first, renewed, moved, rotated)}), 4)
        self.assertEqual(moved["hostname"], "rmq-prod.example.net")
        self.assertEqual(rotated["chain"], self.authority["ca"])
        self.assertEqual(self.acm.certificates[arn]["certificate"], rotated["certificate"])
        self.assertTrue(all("--tags" not in options for options in self.acm.imports()[1:]))

    def test_a_deleted_acm_certificate_is_imported_again(self):
        first = self.ensure()
        del self.acm.certificates[first["certificate_arn"]]
        again = self.ensure()
        self.assertNotEqual(again["certificate_arn"], first["certificate_arn"])
        self.assertIn("--tags", self.acm.imports()[-1])
        self.assertEqual(json.loads(self.secrets.values[PUBLIC])["certificate_arn"], again["certificate_arn"])

    def test_release_waits_for_the_load_balancer_and_tolerates_missing_certificates(self):
        arn = self.ensure()["certificate_arn"]
        self.acm.in_use = 2
        self.assertTrue(release_certificate.release(arn, attempts=3, delay=0))
        self.assertNotIn(arn, self.acm.certificates)
        self.assertTrue(release_certificate.release(arn, attempts=1, delay=0))
        self.acm.in_use = 5
        self.assertFalse(release_certificate.release(arn, attempts=2, delay=0))


if __name__ == "__main__":
    unittest.main()
