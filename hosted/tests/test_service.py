"""Exercise the real DynamoDB transactions, expiry checks and certificate format offline."""
import concurrent.futures
import hashlib
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import boto3
from botocore.exceptions import ClientError
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "api"))
from accounts import Accounts, Denied, Store, fingerprint
from fleet import Fleet, firewall
import service
from sign import issue

INSTANCE = "i-0123456789abcdef0"
PUBLIC = "52.10.5.23"
IP = "18.9.3.4"
NOW = 1800000000
ENDPOINT = os.environ.get("DYNAMO_LOCAL")


def public():
    return Ed25519PrivateKey.generate().public_key().public_bytes(Encoding.OpenSSH, PublicFormat.OpenSSH).decode()


class Transport(unittest.TestCase):
    def test_certificates(self):
        user, host = Ed25519PrivateKey.generate(), Ed25519PrivateKey.generate()
        with tempfile.TemporaryDirectory() as tmp:
            for kind in ("user", "host"):
                result = issue(dict(instance=INSTANCE, type=kind, key=public()), user, host, NOW)
                path = Path(tmp) / "key-cert.pub"
                path.write_text(result["certificate"] + "\n")
                read = subprocess.check_output(["ssh-keygen", "-L", "-f", str(path)], text=True)
                self.assertIn(INSTANCE, read)
                self.assertIn(kind + " certificate", read)
                self.assertIn("Extensions: (none)", read)

    def test_firewall(self):
        ec2 = Mock()
        ec2.describe_security_groups.return_value = {"SecurityGroups": [{"IpPermissions": []}]}
        firewall(ec2, "sg", NOW, IP)
        rules = ec2.authorize_security_group_ingress.call_args.kwargs["IpPermissions"]
        self.assertEqual(rules[0]["IpRanges"][0]["CidrIp"], IP + "/32")
        ec2.describe_security_groups.return_value["SecurityGroups"][0]["IpPermissions"] = rules
        firewall(ec2, "sg", NOW + 100, IP)
        self.assertEqual(ec2.update_security_group_rule_descriptions_ingress.call_count, 0)
        firewall(ec2, "sg", NOW + 200, IP)
        self.assertEqual(ec2.update_security_group_rule_descriptions_ingress.call_count, 1)
        firewall(ec2, "sg", NOW + 1000)
        ec2.revoke_security_group_ingress.assert_called_once()
        rules[0]["IpRanges"][0]["CidrIp"] = "0.0.0.0/0"
        with self.assertRaises(Denied):
            firewall(ec2, "sg", NOW)

    def test_controller_throttling(self):
        aws = service.AWS()
        rejected = ClientError({"Error": {"Code": "TooManyRequestsException"}}, "Invoke")
        with patch.object(service, "invoke", side_effect=[rejected, {"state": "starting"}]) as call, \
                patch("service.time.sleep"):
            self.assertEqual(aws.controller({"controller": "a"}, "status")["state"], "starting")
            self.assertEqual(call.call_count, 2)
        with patch.object(service, "invoke", side_effect=TimeoutError) as call:
            with self.assertRaises(TimeoutError):
                aws.controller({"controller": "a"}, "acquire")
            call.assert_called_once()

    def test_alias_cannot_dispatch_management_commands(self):
        with patch.object(service, "services") as services:
            accounts, fleet = Mock(), Mock()
            services.return_value = accounts, fleet
            context = Mock(invoked_function_arn="arn:aws:lambda:us-west-2:123456789012:function:boiler:a")
            service.handler({"action": "stop", "project": "b"}, context)
            accounts.authenticate.assert_not_called()
            self.assertEqual(fleet.enroll.call_args.args[0], "a")


@unittest.skipUnless(ENDPOINT, "Run hosted/test.sh with DynamoDB Local")
class Integration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not ENDPOINT.startswith("http://127.0.0.1:"):
            raise ValueError("Test database must be local")
        cls.db = boto3.client("dynamodb", endpoint_url=ENDPOINT, aws_access_key_id="test",
                             aws_secret_access_key="test", region_name="us-east-1")

    def setUp(self):
        name = "boiler" + secrets.token_hex(8)
        self.db.create_table(TableName=name, BillingMode="PAY_PER_REQUEST",
            KeySchema=[dict(AttributeName="id", KeyType="HASH")],
            AttributeDefinitions=[dict(AttributeName="id", AttributeType="S")])
        self.addCleanup(self.db.delete_table, TableName=name)
        self.store = Store(self.db, name)
        self.mail = {}
        self.auth = Accounts(self.store, lambda *args: hashlib.sha256(str(args).encode()).hexdigest(),
                             lambda email, code, kid: self.mail.update({kid: code}))
        self.aws = Mock()
        self.aws.controller.return_value = dict(state="terminated")
        self.aws.ec2.describe_security_groups.return_value = {"SecurityGroups": [{"IpPermissions": []}]}
        self.aws.public_ip.return_value = PUBLIC
        self.aws.issue.return_value = dict(certificate="signed")
        self.aws.save_key.return_value = "private-id"
        self.pool = {n: dict(project=n, group=n) for n in ("a", "b")}
        self.fleet = Fleet(self.store, self.aws, self.pool, rate=3600)

    def call(self, key, action, now=NOW, **args):
        req = dict(key=key, ip=IP, action=action, **args)
        result = self.auth.authenticate(req, now)
        return self.fleet.request(result, req, now) if isinstance(result, str) else result

    def start(self, key, email="user@example.org"):
        challenge = self.call(key, "login start", email=email)["challenge"]
        return dict(challenge=challenge, code=self.mail[fingerprint(key)])

    def login(self, key, email="user@example.org"):
        return self.call(key, "login finish", **self.start(key, email))

    def test_replay_expiry_key_binding_and_attempts(self):
        key = public()
        ticket = self.start(key)
        with self.assertRaises(Denied):
            self.call(public(), "login finish", **ticket)
        with self.assertRaises(Denied):
            self.call(key, "login finish", NOW + 300, **ticket)
        for i in range(5):
            wrong = str((int(ticket["code"]) + 1) % 100000000).zfill(8)
            with self.assertRaises(Denied):
                self.call(key, "login finish", challenge=ticket["challenge"], code=wrong)
        with self.assertRaises(Denied):
            self.call(key, "login finish", **ticket)
        ticket = self.start(key)
        self.call(key, "login finish", **ticket)
        with self.assertRaises(Denied):
            self.call(key, "login finish", **ticket)

    def test_signup_race_and_privileges(self):
        a, b = public(), public()
        tickets = {k: self.start(k) for k in [a, b]}
        def finish(k):
            try:
                return self.call(k, "login finish", **tickets[k])
            except Denied:
                return self.call(k, "login finish", **tickets[k])
        with concurrent.futures.ThreadPoolExecutor(2) as executor:
            replies = list(executor.map(finish, [a, b]))
        self.assertEqual(replies[0]["account"], replies[1]["account"])
        self.assertCountEqual(["agent", "owner"], [r["role"] for r in replies])
        owner, agent = (a, b) if replies[0]["role"] == "owner" else (b, a)
        for action in ["stop", "keys approve", "tailnet connect", "keys list"]:
            with self.assertRaises(Denied):
                self.call(agent, action)
        self.call(owner, "keys approve", target=fingerprint(agent))
        self.assertEqual(self.call(agent, "whoami")["role"], "owner")
        self.call(owner, "keys revoke", target=fingerprint(agent))
        self.assertEqual(self.call(agent, "provision")["state"], "revoked")
        self.aws.controller.assert_not_called()

    def test_owner_cannot_revoke_after_losing_authority(self):
        a, b = public(), public()
        self.login(a)
        self.login(b)
        self.call(a, "keys approve", target=fingerprint(b))
        stale = self.store.get("key/" + fingerprint(a))
        self.call(b, "keys revoke", target=fingerprint(a))
        get = self.store.get
        # Simulate A reading its old key just before B commits, then the new account revision.
        with patch.object(self.store, "get", side_effect=lambda name:
                          stale if name == stale["id"] else get(name)):
            with self.assertRaises(Denied):
                self.call(a, "keys revoke", target=fingerprint(b))
        self.assertEqual(self.call(b, "whoami")["role"], "owner")

    def test_trusted_peer_never_merges_email_or_restores_revoked_key(self):
        key, second = public(), public()
        owner = self.call(key, "whoami", trusted_peer="private/1234")
        self.assertEqual(owner["role"], "owner")
        self.assertFalse(self.mail)
        self.assertEqual(self.call(second, "whoami", trusted_peer="private/1234")["role"], "agent")
        self.call(key, "keys revoke", target=fingerprint(second))
        self.assertEqual(self.call(second, "whoami", trusted_peer="private/1234")["state"], "revoked")
        self.assertNotEqual(self.login(public())["account"], owner["account"])

    def test_limits(self):
        for _ in range(5):
            self.start(public())
        with self.assertRaisesRegex(Denied, "Rate limit"):
            self.start(public())

    def test_isolation_and_meters(self):
        a, b, c = public(), public(), public()
        self.login(a)
        self.login(b, "b@example.org")
        self.login(c, "c@example.org")
        for key, project in [(a, "a"), (b, "b")]:
            self.call(key, "provision")
            self.aws.controller.assert_called_with(self.pool[project], "acquire")
        with self.assertRaises(Denied):
            self.call(c, "provision")
        with self.assertRaises(Denied):
            self.call(a, "keys revoke", target=fingerprint(b))
        self.aws.controller.return_value = dict(state="ready", instance=INSTANCE, born=NOW, host=PUBLIC)
        self.assertEqual(self.call(a, "usage", NOW + 60)["worker_seconds"], 60)
        self.assertEqual(self.call(a, "usage", NOW + 60)["estimated_usd_micros"], 60)
        self.fleet.rate = 7200
        self.assertEqual(self.call(a, "usage", NOW + 70)["estimated_usd_micros"], 80)
        self.fleet.quota = 90
        with self.assertRaises(Denied):
            self.call(a, "provision", NOW + 100)
        self.aws.controller.assert_called_with(self.pool["a"], "stop")

    def test_network_and_enrollment(self):
        key, host = public(), public()
        self.login(key)
        self.call(key, "tailnet connect", secret="tskey-auth-" + "x"*30)
        self.call(key, "provision")
        self.aws.controller.return_value = dict(state="starting", instance=INSTANCE, born=NOW)
        event = dict(instance=INSTANCE, key=host)
        with self.assertRaises(Denied):
            self.fleet.enroll("a", event, NOW)
        self.aws.read_key.assert_not_called()
        self.aws.proof.return_value = host
        self.aws.read_key.return_value = "from-vault"
        self.assertEqual(self.fleet.enroll("a", event, NOW)["secret"], "from-vault")
        with self.assertRaises(Denied):
            self.fleet.enroll("a", event, NOW)
        self.aws.read_key.assert_called_once()
        with self.assertRaises(Denied):
            self.call(key, "tailnet disconnect")
        self.aws.controller.return_value.update(state="ready", host=PUBLIC)
        with self.assertRaises(Denied):
            self.call(key, "provision")
        self.aws.controller.return_value["host"] = "100.64.1.8"
        self.assertEqual(self.call(key, "provision")["network"], "tailnet")
        self.aws.ec2.authorize_security_group_ingress.assert_not_called()
        self.aws.controller.return_value = dict(state="terminated")
        self.call(key, "tailnet disconnect")
        self.aws.remove_key.assert_called_once_with("private-id")

    def test_failed_join_stops_without_public_grant(self):
        key, host = public(), public()
        self.login(key)
        self.call(key, "tailnet connect", secret="tskey-auth-" + "x"*30)
        self.call(key, "provision")
        self.aws.controller.return_value = dict(state="starting", instance=INSTANCE, born=NOW)
        self.aws.proof.return_value = host
        event = dict(instance=INSTANCE, key=host)
        self.fleet.enroll("a", event, NOW)
        self.assertEqual(self.fleet.enroll("a", dict(event, failed=True), NOW), {"state": "ok"})
        with self.assertRaisesRegex(Denied, "Tailnet enrollment failed"):
            self.call(key, "provision")
        self.aws.controller.assert_called_with(self.pool["a"], "stop")
        self.aws.ec2.authorize_security_group_ingress.assert_not_called()
        self.aws.read_key.assert_called_once()

    def test_public_endpoint(self):
        key, host = public(), public()
        self.login(key)
        self.call(key, "provision")
        self.aws.controller.return_value = dict(state="starting", instance=INSTANCE, born=NOW)
        self.aws.proof.return_value = host
        self.fleet.enroll("a", dict(instance=INSTANCE, key=host), NOW)
        self.aws.controller.return_value.update(state="ready", host="18.9.3.1")
        with self.assertRaises(Denied):
            self.call(key, "provision")
        self.aws.controller.return_value["host"] = PUBLIC
        self.assertEqual(self.call(key, "provision")["host"], PUBLIC)
        self.aws.ec2.authorize_security_group_ingress.assert_called_once()
