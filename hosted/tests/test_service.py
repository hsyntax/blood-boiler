"""Run the real Blood Lambda and SDK against DynamoDB Local and loopback service fixtures."""
import base64
import concurrent.futures
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import time
import unittest
from urllib.parse import parse_qsl

import boto3
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

ROOT = Path(__file__).resolve().parents[2]
IP = "18.9.3.4"
ENDPOINT = os.environ.get("DYNAMO_LOCAL")
ARN = "arn:aws:lambda:us-east-1:123456789012:function:boiler-"
SERVICES = ("KMS", "SES")


def public():
    return Ed25519PrivateKey.generate().public_key().public_bytes(Encoding.OpenSSH, PublicFormat.OpenSSH).decode()


def fingerprint(key):
    return hashlib.sha256(base64.b64decode(key.split()[1])).hexdigest()


class Denied(Exception):
    pass


class Endpoint(HTTPServer):
    def handle_error(self, request, client_address):
        # An unexpected SDK request must fail the test even if the call expects denial.
        raise


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, data, status=200, **headers):
        raw = (data if isinstance(data, str) else json.dumps(data)).encode()
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def signed(self):
        self.server.test.assertTrue(self.headers["Authorization"].startswith("AWS4-HMAC-SHA256 "))
        self.server.test.assertEqual(self.headers["X-Amz-Security-Token"], "mock-token")

    def do_GET(self):
        t = self.server.test
        if self.path == "/2018-06-01/runtime/invocation/next":
            if self.server.result is not None:
                self.server.done = True
                return self.reply({}, 410)
            return self.reply(self.server.event, **{
                "Lambda-Runtime-Aws-Request-Id": "req",
                "Lambda-Runtime-Invoked-Function-Arn": ARN + self.server.function,
            })
        t.fail("Unexpected GET")

    def do_POST(self):
        t = self.server.test
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/2018-06-01/runtime/invocation/req/response":
            t.assertIsNone(self.headers.get("Authorization"))
            self.server.result = json.loads(body)
            return self.reply({}, 202)
        self.signed()
        target = self.headers.get("X-Amz-Target")
        if target:
            data = json.loads(body)
            if target == "TrentService.GenerateMac":
                t.assertEqual(data["MacAlgorithm"], "HMAC_SHA_256")
                mac = hashlib.sha256(base64.b64decode(data["Message"])).digest()
                return self.reply(dict(Mac=base64.b64encode(mac).decode(), KeyId=data["KeyId"],
                                       MacAlgorithm=data["MacAlgorithm"]))
            t.fail("Unexpected AWS operation")
        query = dict(parse_qsl(body))
        if query["Action"] == "SendEmail":
            text = query["Message.Body.Text.Data"]
            kid = re.search(r"Key ID ([a-f0-9]{64})", text)[1]
            t.mail[kid] = re.search(r"code is ([0-9]{8})", text)[1]
            return self.reply('<SendEmailResponse xmlns="http://ses.amazonaws.com/doc/2010-12-01/">'
                              '<SendEmailResult><MessageId>sent</MessageId></SendEmailResult></SendEmailResponse>')
        t.fail("Unexpected AWS query")


@unittest.skipUnless(ENDPOINT, "Run hosted/test.sh with DynamoDB Local")
class Integration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", ENDPOINT):
            raise ValueError("Test database must be local")
        cls.db = boto3.client("dynamodb", endpoint_url=ENDPOINT, aws_access_key_id="test",
                             aws_secret_access_key="test", region_name="us-east-1")

    def setUp(self):
        name = "boiler" + secrets.token_hex(8)
        self.db.create_table(TableName=name, BillingMode="PAY_PER_REQUEST",
            KeySchema=[dict(AttributeName="id", KeyType="HASH")],
            AttributeDefinitions=[dict(AttributeName="id", AttributeType="S")])
        self.addCleanup(self.db.delete_table, TableName=name)
        self.table = name
        self.mail = {}

    def invoke(self, event, function="api"):
        # Separate Runtime API listeners let two Lambda invocations race on one database.
        with Endpoint(("127.0.0.1", 0), Handler) as server:
            server.event, server.function, server.test = event, function, self
            server.timeout, server.done, server.result = 0.1, False, None
            endpoint = "127.0.0.1:" + str(server.server_port)
            env = dict(AWS_LAMBDA_RUNTIME_API=endpoint, AWS_ACCESS_KEY_ID="test", AWS_SECRET_ACCESS_KEY="test",
                       AWS_SESSION_TOKEN="mock-token", AWS_REGION="us-east-1", AWS_ENDPOINT_URL_DYNAMODB=ENDPOINT,
                       PREFIX="boiler", TABLE=self.table,
                       OTP_KEY="alias/boiler", FROM_EMAIL="hello@example.org")
            env.update({"AWS_ENDPOINT_URL_" + name: "http://" + endpoint for name in SERVICES})
            with subprocess.Popen([ROOT / "dist/control"], env=env, stderr=subprocess.PIPE) as process:
                try:
                    deadline = time.monotonic() + 15
                    while not server.done and process.poll() is None:
                        if time.monotonic() > deadline:
                            self.fail("Timed out waiting for hosted Lambda")
                        server.handle_request()
                    stderr = process.communicate(timeout=3)[1].decode()
                    self.assertTrue(server.done, stderr)
                finally:
                    if process.poll() is None:
                        process.kill()
        if server.result["state"] == "error":
            raise Denied(server.result.get("message", ""))
        return server.result

    def call(self, key, action, **args):
        return self.invoke(dict(key=key, ip=IP, action=action, **args))

    def start(self, key, email="user@example.org"):
        challenge = self.call(key, "login start", email=email)["challenge"]
        return dict(challenge=challenge, code=self.mail[fingerprint(key)])

    def challenge_row(self, ticket):
        return self.db.get_item(TableName=self.table, ConsistentRead=True,
                                Key={"id": {"S": "otp/" + ticket["challenge"]}}).get("Item")

    def login(self, key, email="user@example.org"):
        result = self.call(key, "login finish", **self.start(key, email))
        self.assertEqual(result["key"], fingerprint(key))
        return result

    def test_replay_expiry_key_binding_and_attempts(self):
        key = public()
        ticket = self.start(key)
        with self.assertRaises(Denied):
            self.call(public(), "login finish", **ticket)
        self.db.update_item(TableName=self.table, Key={"id": {"S": "otp/" + ticket["challenge"]}},
                            UpdateExpression="SET expires = :v", ExpressionAttributeValues={":v": {"N": "1"}})
        with self.assertRaises(Denied):
            self.call(key, "login finish", **ticket)
        ticket = self.start(key)
        for _ in range(5):
            wrong = str((int(ticket["code"]) + 1) % 100000000).zfill(8)
            with self.assertRaises(Denied):
                self.call(key, "login finish", challenge=ticket["challenge"], code=wrong)
        with self.assertRaises(Denied):
            self.call(key, "login finish", **ticket)
        ticket = self.start(key)
        self.assertEqual(self.challenge_row(ticket)["key"]["S"], fingerprint(key))
        self.call(key, "login finish", **ticket)
        # A registered key cannot call login finish again, even if the OTP survived.
        self.assertIsNone(self.challenge_row(ticket))
        with self.assertRaises(Denied):
            self.call(key, "login finish", **ticket)

    def test_pending_challenge_cannot_rebind_a_key_after_a_lost_reply(self):
        key = public()
        first = self.start(key)
        pending = self.start(key, "second@example.org")
        self.call(key, "login finish", **first)  # Discard the successful reply.
        self.assertIsNone(self.challenge_row(first))
        self.assertIsNotNone(self.challenge_row(pending))
        identity = self.call(key, "whoami")
        self.assertEqual(identity["role"], "owner")
        for ticket in [first, pending]:
            with self.assertRaises(Denied):
                self.call(key, "login finish", **ticket)
            self.assertEqual(self.call(key, "whoami"), identity)
        self.assertEqual(self.login(public())["account"], identity["account"])
        self.assertNotEqual(self.login(public(), "second@example.org")["account"], identity["account"])

    def test_signup_race_and_privileges(self):
        a, b = public(), public()
        tickets = {k: self.start(k) for k in [a, b]}

        def finish(k):
            try:
                return self.call(k, "login finish", **tickets[k])
            except Denied as exc:
                self.assertIn("State changed", str(exc))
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
        self.assertEqual(self.call(agent, "whoami")["state"], "revoked")

    def test_owners_cannot_revoke_each_other(self):
        a, b = public(), public()
        self.login(a)
        self.login(b)
        self.call(a, "keys approve", target=fingerprint(b))

        def revoke(pair):
            try:
                return self.call(pair[0], "keys revoke", target=fingerprint(pair[1]))["state"]
            except Denied:
                return "denied"

        with concurrent.futures.ThreadPoolExecutor(2) as executor:
            results = list(executor.map(revoke, [(a, b), (b, a)]))
        self.assertEqual(results.count("ok"), 1)
        self.assertCountEqual([self.call(key, "whoami")["state"] for key in (a, b)], ["ok", "revoked"])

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
        # Seed the current and next windows so crossing a 10-minute boundary cannot flake.
        email = "user@example.org"
        digest = hashlib.sha256(email.encode()).hexdigest()
        window = int(time.time()) // 600
        for i in (window, window + 1):
            self.db.put_item(TableName=self.table, Item={
                "id": {"S": f"rate/email/{i}/{digest}"}, "attempts": {"N": "5"}})
        with self.assertRaisesRegex(Denied, "Rate limit"):
            self.start(public(), email.upper())
        self.assertFalse(self.mail)

    def test_owner_commands_are_limited_to_the_account(self):
        owner, agent, other = public(), public(), public()
        self.login(owner)
        self.login(agent)
        self.login(other, "another@example.org")
        keys = self.call(owner, "keys list")["keys"]
        self.assertCountEqual([key["key"] for key in keys], [fingerprint(owner), fingerprint(agent)])
        for target in (owner, other):
            with self.assertRaises(Denied):
                self.call(owner, "keys revoke", target=fingerprint(target))
        for action in ("provision", "stop", "status", "usage", "tailnet connect", "sweep"):
            with self.assertRaises(Denied):
                self.call(owner, action)
        with self.assertRaisesRegex(Denied, "Invalid invocation"):
            self.invoke(dict(key=owner, action="whoami"), "api:other")
