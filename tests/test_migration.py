import copy
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock
from urllib.parse import parse_qs, unquote, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "migration"))
from migrate import Cluster, ActiveShovel, UnsettledCounts, apply_topology, backlog, shovel_uri, topology


class MigrationTests(unittest.TestCase):
    def setUp(self):
        self.raw = {"queues": [{"name": "orders", "durable": True, "auto_delete": False,
                                "arguments": {"x-queue-mode": "lazy"}}],
                    "exchanges": [], "bindings": [], "policies": [
                        {"name": "old", "definition": {"ha-mode": "all"}},
                        {"name": "dlx", "definition": {"ha-mode": "all", "dead-letter-exchange": "parking"}}],
                    "parameters": [{"value": "sensitive"}], "users": [{"name": "old-admin"}]}
        q = {"name": "orders", "durable": True, "auto_delete": False, "type": "quorum", "arguments": {},
             "consumers": 0, "messages_unacknowledged": 0, "messages_ready": 4,
             "online": ["1", "2", "3"], "members": ["1", "2", "3"]}
        self.blue, self.green = Mock(vhost="/"), Mock(vhost="/")
        self.blue.queue_stats.return_value = q
        self.green.queue_stats.return_value = dict(q, messages_ready=0)
        self.green.api.return_value = None

    def test_conversion_preserves_other_policy_and_excludes_credentials(self):
        original = copy.deepcopy(self.raw)
        result = topology(self.raw, True)
        self.assertEqual(result["queues"][0]["arguments"], {"x-queue-type": "quorum"})
        self.assertEqual(result["policies"], [{"name": "dlx", "definition": {"dead-letter-exchange": "parking"}}])
        self.assertEqual(set(result), {"queues", "policies", "bindings", "exchanges"})
        self.assertEqual(self.raw, original)

    def test_stream_and_transient_queues_require_separate_plan(self):
        for change in [{"type": "stream"}, {"auto_delete": True}, {"durable": False}, {"exclusive": True}]:
            data = copy.deepcopy(self.raw)
            data["queues"][0].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                topology(data, True)

    def test_import_refuses_existing_conflict_before_post(self):
        plan = topology(self.raw, True)
        existing = copy.deepcopy(plan)
        existing["queues"][0]["name"] = "unrelated"
        self.green.definitions.return_value = existing
        with self.assertRaisesRegex(ValueError, "conflicting"):
            apply_topology(self.green, plan)
        self.green.api.assert_not_called()

    def test_shovel_credentials_vhost_and_hostname_verification(self):
        uri = urlsplit(shovel_uri("blue.internal", 5671, "app/a", "user@a", "p/%?#", "/blue.pem"))
        self.assertEqual(uri.scheme, "amqps")
        self.assertEqual(unquote(uri.password), "p/%?#")
        self.assertEqual(uri.path, "/app%2Fa")
        self.assertEqual(parse_qs(uri.query), {"verify": ["verify_peer"], "cacertfile": ["/blue.pem"],
                                               "server_name_indication": ["blue.internal"]})

    def test_plaintext_requires_explicit_boolean(self):
        settings = {"management": "http://blue.internal", "vhost": "/"}
        for options in ({}, {"tls_enabled": "false"}, {"tls_enabled": None}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                Cluster({**settings, **options}, "BLUE")

    def test_plaintext_shovel_uri(self):
        uri = urlsplit(shovel_uri("blue.internal", 5672, "/", "user", "p@ss", None))
        self.assertEqual((uri.scheme, uri.port, uri.path, uri.query), ("amqp", 5672, "/%2F", ""))
        self.assertEqual(unquote(uri.password), "p@ss")

    def test_active_shovel_cannot_be_overwritten(self):
        self.green.api.return_value = {"value": {}}
        with self.assertRaises(ActiveShovel):
            backlog(self.blue, self.green, "orders", 4, start=True)
        self.assertEqual([c.args[0] for c in self.green.api.call_args_list], ["GET"])

    def test_total_mismatch_and_unacked_prevent_transfer(self):
        with self.assertRaises(UnsettledCounts):
            backlog(self.blue, self.green, "orders", 5, start=True)
        self.blue.queue_stats.return_value["messages_unacknowledged"] = 1
        with self.assertRaises(UnsettledCounts):
            backlog(self.blue, self.green, "orders", 4, start=True)
        self.assertTrue(all(c.args[0] == "GET" for c in self.green.api.call_args_list))

    def test_reject_limited_queue(self):
        self.green.queue_stats.return_value["effective_policy_definition"] = {"max-length": 20}
        with self.assertRaisesRegex(ValueError, "limits"):
            backlog(self.blue, self.green, "orders", 4, start=True)
        self.assertTrue(all(c.args[0] == "GET" for c in self.green.api.call_args_list))

    def test_refuse_missing_replicas(self):
        self.green.queue_stats.return_value["online"] = ["1", "2"]
        with self.assertRaisesRegex(ValueError, "replicas"):
            backlog(self.blue, self.green, "orders", 4, start=True)
        self.assertTrue(all(c.args[0] == "GET" for c in self.green.api.call_args_list))
