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
import tempfile
import time
import unittest
from urllib.parse import parse_qsl, unquote

import boto3
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import (
    Encoding, PublicFormat, PrivateFormat, NoEncryption, load_ssh_private_key, load_ssh_public_identity,
)

ROOT = Path(__file__).resolve().parents[2]

INSTANCE = "i-0123456789abcdef0"
PUBLIC = "52.10.5.23"
IP = "18.9.3.4"
ENDPOINT = os.environ.get("DYNAMO_LOCAL")
TAILNET_KEY = "tskey-auth-" + "x" * 30
ARN = "arn:aws:lambda:us-east-1:123456789012:function:boiler-"
SERVICES = ("EC2", "KMS", "SES", "LAMBDA", "SECRETS_MANAGER", "S3")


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
        self.signed()
        t.assertEqual(unquote(self.path), f"/bucket-aaa/enroll/ROLEaaa:{INSTANCE}/host")
        self.reply(t.proof + " root@worker\n")

    def do_POST(self):
        t = self.server.test
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/2018-06-01/runtime/invocation/req/error":
            t.assertIsNone(self.headers.get("Authorization"))
            if self.server.function == "sign":
                t.assertEqual(json.loads(body), dict(errorMessage="Signing failed", errorType="SigningError"))
                self.server.result = dict(state="error", message="Signing failed")
            else:
                t.assertEqual(json.loads(body)["errorType"], "SweepError")
                self.server.result = dict(state="error", message="Sweep failed")
            return self.reply({}, 202)
        if self.path == "/2018-06-01/runtime/invocation/req/response":
            t.assertIsNone(self.headers.get("Authorization"))
            self.server.result = json.loads(body)
            return self.reply({}, 202)
        self.signed()
        if self.path.startswith("/2015-03-31/functions/"):
            return self.invoke(self.path.split("/")[3], json.loads(body))
        target = self.headers.get("X-Amz-Target")
        if target:
            data = json.loads(body)
            if self.server.function == "sign":
                return self.authority(target, data)
            if target == "TrentService.GenerateMac":
                t.assertEqual(data["MacAlgorithm"], "HMAC_SHA_256")
                mac = hashlib.sha256(base64.b64decode(data["Message"])).digest()
                return self.reply(dict(Mac=base64.b64encode(mac).decode(), KeyId=data["KeyId"],
                                       MacAlgorithm=data["MacAlgorithm"]))
            if target.startswith("secretsmanager.") and hasattr(t, "secrets_request"):
                return t.secrets_request(self, target, data)
            if target == "secretsmanager.CreateSecret":
                t.assertTrue(data["Name"].startswith("boiler/tailnet/"))
                t.vault = dict(ARN="arn:aws:secretsmanager:us-east-1:123456789012:secret:" + data["Name"],
                               Name=data["Name"], VersionId=data["ClientRequestToken"])
                t.secret = data["SecretString"]
                return self.reply(t.vault)
            t.assertEqual(data["SecretId"], t.vault["ARN"])
            if target == "secretsmanager.GetSecretValue":
                t.reads += 1
                return self.reply(dict(t.vault, SecretString=t.secret))
            t.assertEqual(target, "secretsmanager.DeleteSecret")
            t.assertTrue(data["ForceDeleteWithoutRecovery"])
            t.secret = None
            return self.reply({})
        query = dict(parse_qsl(body))
        if query["Action"] == "SendEmail":
            text = query["Message.Body.Text.Data"]
            kid = re.search(r"Key ID ([a-f0-9]{64})", text)[1]
            t.mail[kid] = re.search(r"code is ([0-9]{8})", text)[1]
            return self.reply('<SendEmailResponse xmlns="http://ses.amazonaws.com/doc/2010-12-01/">'
                              '<SendEmailResult><MessageId>sent</MessageId></SendEmailResult></SendEmailResponse>')
        action = query["Action"]
        self.reply(f"<{action}Response>{self.ec2(query)}</{action}Response>")

    def authority(self, target, data):
        t = self.server.test
        name = data.get("SecretId", data.get("Name"))
        t.assertIn(name, ("boiler/ca/user", "boiler/ca/host"))
        t.ca_calls.append((target, name))
        arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:" + name + "-AbCdEf"
        if target == "secretsmanager.GetSecretValue":
            if t.deny_ca:
                return self.reply({"__type": "AccessDeniedException"}, 400)
            if name not in t.cas:
                return self.reply({"__type": "ResourceNotFoundException"}, 400)
            return self.reply(dict(ARN=arn, VersionId="1" * 32, SecretString=t.cas[name]))
        t.assertEqual(target, "secretsmanager.CreateSecret")
        if t.race_ca:
            t.race_ca = False
            t.cas[name] = private_key()
            return self.reply({"__type": "ResourceExistsException"}, 400)
        t.assertNotIn(name, t.cas)
        t.cas[name] = data["SecretString"]
        if t.lost_reply:
            t.lost_reply = False
            return self.reply({"__type": "InternalServiceError"}, 500)
        return self.reply(dict(ARN=arn, Name=name, VersionId=data["ClientRequestToken"]))

    def invoke(self, name, data):
        t = self.server.test
        if name == "boiler-sign":
            t.assertEqual(data["instance"], INSTANCE)
            t.issued.append(data)
            if t.fail_sign:
                return self.reply({}, **{"X-Amz-Function-Error": "Unhandled"})
            if data["type"] == "user" and t.before_sign:
                t.before_sign()
            return self.reply(t.invoke(data, "sign"))
        t.assertIn(name, t.pool)
        t.calls.append((name, data["action"]))
        if t.throttle:
            t.throttle = False
            return self.reply({"message": "busy"}, 429, **{"x-amzn-errortype": "TooManyRequestsException"})
        if t.drop_acquire and data["action"] == "acquire":
            return  # Lost reply after dispatch, no retry allowed.
        self.reply(t.status)

    def ec2(self, data):
        t = self.server.test
        action = data["Action"]
        if action == "DescribeInstances":
            t.assertEqual(data["InstanceId.1"], INSTANCE)
            result = (f"<reservationSet><item><instancesSet><item><instanceId>{INSTANCE}</instanceId>"
                    f"<instanceState><name>running</name></instanceState><ipAddress>{PUBLIC}</ipAddress>"
                    "<tagSet><item><key>Project</key><value>aaa</value></item>"
                    "<item><key>Role</key><value>worker</value></item>"
                    "<item><key>aws:ec2launchtemplate:id</key><value>lt-aaa</value></item></tagSet>"
                    "<groupSet><item><groupId>sg-aaa</groupId></item></groupSet>"
                    "</item></instancesSet></item></reservationSet>")
            if t.mismatch:
                replacement = "i-0123456789abcdef1" if t.mismatch == INSTANCE else "foreign"
                return result.replace(">" + t.mismatch + "<", ">" + replacement + "<")
            return result
        if action == "DescribeSecurityGroups":
            rules = "".join(
                "<item><ipProtocol>tcp</ipProtocol><fromPort>22</fromPort><toPort>22</toPort>"
                f"<ipRanges><item><cidrIp>{cidr}</cidrIp><description>boiler-{expiry}</description>"
                "</item></ipRanges></item>" for cidr, expiry in t.rules.items())
            return (f"<securityGroupInfo><item><groupId>{data['GroupId.1']}</groupId>"
                    f"<ipPermissions>{rules}</ipPermissions></item></securityGroupInfo>")
        t.assertEqual(data["GroupId"], "sg-aaa")
        t.writes.append(action)
        if action == "RevokeSecurityGroupIngress":
            del t.rules[data["CidrIp"]]
        else:
            t.assertIn(action, ["AuthorizeSecurityGroupIngress", "UpdateSecurityGroupRuleDescriptionsIngress"])
            t.assertEqual(data["IpPermissions.1.IpProtocol"], "tcp")
            for port in ["FromPort", "ToPort"]:
                t.assertEqual(data["IpPermissions.1." + port], "22")
            prefix = "IpPermissions.1.IpRanges.1."
            t.assertEqual(data[prefix + "CidrIp"], IP + "/32")
            t.rules[IP + "/32"] = int(data[prefix + "Description"].removeprefix("boiler-"))
        return "<return>true</return>"


def private_key():
    return Ed25519PrivateKey.generate().private_bytes(Encoding.PEM, PrivateFormat.OpenSSH, NoEncryption()).decode()


class Runtime(unittest.TestCase):
    def setUp(self):
        self.cas, self.ca_calls = {}, []
        self.race_ca = self.lost_reply = self.deny_ca = False

    def invoke(self, event, function="api"):
        # Separate Runtime API listeners let two Lambda invocations race on one database.
        with Endpoint(("127.0.0.1", 0), Handler) as server:
            server.event, server.function, server.test = event, function, self
            server.timeout, server.done, server.result = 0.1, False, None
            endpoint = "127.0.0.1:" + str(server.server_port)
            env = dict(AWS_LAMBDA_RUNTIME_API=endpoint, AWS_ACCESS_KEY_ID="test", AWS_SECRET_ACCESS_KEY="test",
                       AWS_SESSION_TOKEN="mock-token", AWS_REGION="us-east-1", PREFIX="boiler")
            signer = function == "sign"
            if not signer:
                env.update(AWS_ENDPOINT_URL_DYNAMODB=ENDPOINT, PRICE=str(self.price), QUOTA=str(self.quota),
                           TABLE=self.table, SIGNER="boiler-sign", OTP_KEY="alias/boiler", FROM_EMAIL="hello@example.org")
            binary = ROOT / "dist" / ("signer" if signer else "control")
            env.update({"AWS_ENDPOINT_URL_" + name: "http://" + endpoint for name in SERVICES})
            with subprocess.Popen([binary], env=env, stderr=subprocess.PIPE) as process:
                try:
                    deadline = time.monotonic() + 15
                    while not server.done and process.poll() is None:
                        if time.monotonic() > deadline:
                            self.fail("Timed out waiting for hosted Lambda")
                        server.handle_request()
                    stderr = process.communicate(timeout=3)[1].decode()
                    self.assertTrue(server.done, stderr)
                    self.assertNotIn(TAILNET_KEY, stderr)
                    self.assertNotIn("PRIVATE KEY", stderr)
                finally:
                    if process.poll() is None:
                        process.kill()
        if server.result.get("state") == "error":
            raise Denied(server.result.get("message", ""))
        return server.result

class Signer(Runtime):
    def sign(self, kind="user", instance=INSTANCE):
        key = public()
        start = int(time.time())
        reply = self.invoke(dict(instance=instance, type=kind, key=key), "sign")
        end = int(time.time())
        other = "host" if kind == "user" else "user"
        self.assertEqual(set(reply), {"certificate", other + "_ca"})
        cert = load_ssh_public_identity(reply["certificate"].encode())
        cert.verify_cert_signature()

        def public_line(k):
            return k.public_bytes(Encoding.OpenSSH, PublicFormat.OpenSSH).decode()

        def authority(role):
            return public_line(load_ssh_private_key(self.cas["boiler/ca/" + role].encode(), None).public_key())

        self.assertEqual(public_line(cert.signature_key()), authority(kind))
        self.assertEqual(reply[other + "_ca"], authority(other))
        self.assertEqual(public_line(cert.public_key()), key)
        self.assertEqual(cert.key_id, instance.encode())
        self.assertEqual(cert.valid_principals, [instance.encode()])
        self.assertEqual((cert.extensions, cert.critical_options), ({}, {}))
        self.assertTrue(start <= cert.valid_after + 60 <= end)
        self.assertEqual(cert.valid_before - cert.valid_after, 60 + (900 if kind == "user" else 25200))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "key-cert.pub"
            path.write_text(reply["certificate"] + "\n")
            read = subprocess.check_output(["ssh-keygen", "-L", "-f", str(path)], text=True)
            self.assertIn(kind + " certificate", read)

    def test_existing_authorities_and_renewal(self):
        self.cas = {"boiler/ca/" + role: private_key() for role in ("user", "host")}
        self.sign()
        self.sign("host")
        self.sign(instance="i-0123456789abcdef1")
        self.assertEqual([op for op, _ in self.ca_calls], ["secretsmanager.GetSecretValue"] * 6)

    def test_concurrent_creator_wins(self):
        self.race_ca = True
        self.sign()
        self.sign("host")
        self.assertEqual(self.ca_calls[2], ("secretsmanager.GetSecretValue", "boiler/ca/user"))

    def test_lost_create_reply_fails_closed_and_retry_loads_winner(self):
        self.lost_reply = True
        with self.assertRaises(Denied):
            self.sign()
        self.assertEqual(len(self.ca_calls), 2)
        self.sign()

    def test_invalid_inputs_never_access_cas(self):
        for change in [dict(type="admin"), dict(instance="i-abc"), dict(key="ssh-ed25519 bad")]:
            with self.assertRaises(Denied):
                self.invoke(dict(type="user", instance=INSTANCE, key=public()) | change, "sign")
        self.assertEqual(self.ca_calls, [])

    def test_invalid_or_inaccessible_authority_is_never_regenerated(self):
        self.deny_ca = True
        with self.assertRaises(Denied):
            self.sign()
        self.deny_ca = False
        self.cas["boiler/ca/user"] = "malformed"
        with self.assertRaises(Denied):
            self.sign()
        self.cas["boiler/ca/user"] = self.cas["boiler/ca/host"] = private_key()
        with self.assertRaises(Denied):
            self.sign()
        self.assertTrue(all(op == "secretsmanager.GetSecretValue" for op, _ in self.ca_calls))


@unittest.skipUnless(ENDPOINT, "Run hosted/test.sh with DynamoDB Local")
class LambdaFixture(Runtime):
    @classmethod
    def setUpClass(cls):
        if not re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", ENDPOINT):
            raise ValueError("Test database must be local")
        cls.db = boto3.client("dynamodb", endpoint_url=ENDPOINT, aws_access_key_id="test",
                             aws_secret_access_key="test", region_name="us-east-1")

    def setUp(self):
        super().setUp()
        name = "boiler" + secrets.token_hex(8)
        self.db.create_table(TableName=name, BillingMode="PAY_PER_REQUEST",
            KeySchema=[dict(AttributeName="id", KeyType="HASH")],
            AttributeDefinitions=[dict(AttributeName=k, AttributeType=v)
                                  for k, v in [("id", "S"), ("cleanup", "S"), ("due", "N")]],
            GlobalSecondaryIndexes=[dict(IndexName="cleanup", Projection=dict(ProjectionType="KEYS_ONLY"),
                KeySchema=[dict(AttributeName="cleanup", KeyType="HASH"), dict(AttributeName="due", KeyType="RANGE")])])
        self.addCleanup(self.db.delete_table, TableName=name)
        self.table = name
        self.pool = {p: dict(project=p, controller=p, group="sg-" + p, region="us-east-1",
                             bucket="bucket-" + p, template="lt-" + p, worker_role="role-" + p,
                             worker_role_id="ROLE" + p) for p in ("aaa", "bbb")}
        self.db.put_item(TableName=name, Item={"id": {"S": "pool"}, "config": {"S": json.dumps(self.pool)}})
        self.status = dict(state="terminated")
        self.calls, self.writes, self.issued = [], [], []
        self.mail, self.rules = {}, {}
        self.price, self.quota = 3600, 36000
        self.reads = 0
        self.secret = self.before_sign = None
        self.throttle = self.drop_acquire = self.fail_sign = False
        self.proof = public()
        self.mismatch = None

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

    def start_worker(self, private=False):
        key = public()
        self.login(key)
        if private:
            self.call(key, "tailnet connect", secret=TAILNET_KEY)
        self.call(key, "provision")
        self.status = dict(state="starting", instance=INSTANCE, born=int(time.time()))
        return key

    def enroll(self, **args):
        return self.invoke(dict(instance=INSTANCE, key=self.proof, **args), "api:aaa")

    def ready(self):
        key = self.start_worker()
        self.enroll()
        self.status.update(state="ready", host=PUBLIC)
        return key


class Integration(LambdaFixture):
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
        self.assertEqual(self.call(agent, "provision")["state"], "revoked")
        self.assertFalse(self.calls)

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

    def test_isolation_and_meters(self):
        a, b, c = public(), public(), public()
        self.login(a)
        self.login(b, "b@example.org")
        self.login(c, "c@example.org")
        for key, project in [(a, "aaa"), (b, "bbb")]:
            self.call(key, "provision")
            self.assertEqual(self.calls[-1], (project, "acquire"))
        with self.assertRaisesRegex(Denied, "No available worker stacks"):
            self.call(c, "provision")
        with self.assertRaises(Denied):
            self.call(a, "keys revoke", target=fingerprint(b))
        self.status = dict(state="ready", instance=INSTANCE, born=int(time.time()) - 60, host=PUBLIC)
        first = self.call(a, "usage")
        self.assertGreaterEqual(first["worker_seconds"], 60)
        self.assertEqual(first["estimated_usd_micros"], first["worker_seconds"])
        self.price = 7200
        # The first interval retains its original price, including across a retry.
        later = self.call(a, "usage")
        elapsed = later["worker_seconds"] - first["worker_seconds"]
        self.assertGreaterEqual(elapsed, 0)
        self.assertEqual(later["estimated_usd_micros"], first["estimated_usd_micros"] + 2 * elapsed)
        self.quota = 60
        with self.assertRaisesRegex(Denied, "Worker quota exhausted"):
            self.call(a, "provision")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))

    def test_auth_and_revocation_survive_broken_registry(self):
        self.db.delete_item(TableName=self.table, Key={"id": {"S": "pool"}})
        owner, agent = public(), public()
        self.login(owner)
        self.login(agent)
        self.call(owner, "keys revoke", target=fingerprint(agent))
        self.assertEqual(self.call(agent, "whoami")["state"], "revoked")
        self.assertEqual(self.call(owner, "tailnet status")["network"], "public")
        self.assertEqual(self.call(owner, "status")["state"], "terminated")
        with self.assertRaisesRegex(Denied, "Invalid worker registry"):
            self.call(owner, "provision")

    def test_standalone_account_gets_network_on_first_assignment(self):
        key = public()
        uid = self.login(key)["account"]
        account = dict(TableName=self.table, Key={"id": {"S": "user/" + uid}})
        remove = dict(UpdateExpression="REMOVE #n", ExpressionAttributeNames={"#n": "network"})
        self.db.update_item(**account, **remove)
        self.assertEqual(self.call(key, "tailnet status")["network"], "public")
        self.assertNotIn("network", self.db.get_item(**account)["Item"])
        self.call(key, "provision")
        self.assertEqual(self.calls[-1], ("aaa", "acquire"))
        self.assertEqual(self.db.get_item(**account)["Item"]["network"], {"S": "public"})
        self.db.update_item(**account, **remove)
        with self.assertRaisesRegex(Denied, "Unknown network"):
            self.call(key, "provision")

    def test_invalid_first_provision_never_claims_a_stack(self):
        key = public()
        uid = self.login(key)["account"]
        for source in ("100.64.0.10", "10.1.2.3"):
            with self.assertRaisesRegex(Denied, "public IPv4"):
                self.invoke(dict(key=key, ip=source, action="provision"))
        self.db.put_item(TableName=self.table, Item={
            "id": {"S": "usage/" + uid}, "seconds": {"N": str(self.quota)},
            "microdollar_seconds": {"N": "0"}, "rev": {"N": "1"}, "until": {"N": "0"}})
        with self.assertRaisesRegex(Denied, "quota exhausted"):
            self.call(key, "provision")
        self.assertFalse(self.calls)
        for name in self.pool:
            self.assertNotIn("Item", self.db.get_item(TableName=self.table, Key={"id": {"S": "tenant/" + name}}))
        account = self.db.get_item(TableName=self.table, Key={"id": {"S": "user/" + uid}})["Item"]
        self.assertNotIn("project", account)

    def test_stop_and_quota_drain_despite_firewall_failure(self):
        key = self.ready()
        self.rules["0.0.0.0/0"] = int(time.time()) + 900
        with self.assertRaisesRegex(Denied, "Unexpected worker ingress"):
            self.call(key, "stop")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))
        self.calls.clear()
        self.status["born"] -= 60
        self.quota = 30
        with self.assertRaisesRegex(Denied, "Sweep failed"):
            self.invoke({"project": "aaa"}, "sweep")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))
        # Once the malformed rule is repaired, sweep closes even unexpired grants.
        self.rules = {IP + "/32": int(time.time()) + 900}
        self.status["state"] = "draining"
        self.quota = 0
        self.invoke({"project": "aaa"}, "sweep")
        self.assertFalse(self.rules)

    def test_stop_survives_damaged_meter(self):
        key = self.ready()
        uid = self.call(key, "whoami")["account"]
        self.db.put_item(TableName=self.table, Item={"id": {"S": "usage/" + uid}, "rev": {"N": "1"}})
        with self.assertRaisesRegex(Denied, "Invalid metering record"):
            self.call(key, "stop")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))

    def test_failed_signing_consumes_grant_and_sweep_stops_worker(self):
        self.start_worker()
        self.fail_sign = True
        with self.assertRaises(Denied):
            self.enroll()
        self.fail_sign = False
        with self.assertRaises(Denied):
            self.enroll()
        self.assertEqual(len(self.issued), 1)
        self.invoke({"project": "aaa"}, "sweep")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))

    def test_worker_reports_lost_enrollment_reply(self):
        key = self.start_worker()
        self.enroll()  # Reply lost after the transaction.
        with self.assertRaises(Denied):
            self.invoke(dict(instance=INSTANCE, key=public(), failed=True), "api:aaa")
        for _ in range(2):
            self.assertEqual(self.enroll(failed=True)["state"], "ok")
        with self.assertRaises(Denied):
            self.enroll()
        self.assertEqual(self.call(key, "provision")["state"], "draining")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))
        self.assertFalse(self.writes)

    def test_worker_failure_fences_delayed_enrollment(self):
        self.start_worker(private=True)
        self.enroll(failed=True)
        with self.assertRaises(Denied):
            self.enroll()
        self.invoke({"project": "aaa"}, "sweep")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))
        self.assertEqual(self.reads, 0)
        self.assertFalse(self.issued)

    def test_controller_throttling(self):
        key = self.start_worker()
        self.calls.clear()
        self.throttle = True
        self.assertEqual(self.call(key, "status")["state"], "starting")
        self.assertEqual(self.calls, [("aaa", "status")] * 2)
        self.drop_acquire = True
        with self.assertRaises(Denied):
            self.call(key, "provision")
        self.assertEqual(self.calls.count(("aaa", "acquire")), 1)

    def test_alias_cannot_dispatch_management_commands(self):
        key = self.start_worker()
        with self.assertRaises(Denied):
            self.invoke(dict(key=key, action="stop", project="aaa"), "api:bbb")
        self.assertNotIn(("aaa", "stop"), self.calls)
        self.assertFalse(self.issued)

    def test_network_and_enrollment(self):
        key = self.start_worker(private=True)
        with self.assertRaises(Denied):
            self.invoke(dict(instance=INSTANCE, key=public()), "api:aaa")
        self.assertEqual(self.reads, 0)
        self.assertEqual(self.enroll()["secret"], TAILNET_KEY)
        with self.assertRaises(Denied):
            self.enroll()
        self.assertEqual(self.reads, 1)
        with self.assertRaises(Denied):
            self.call(key, "tailnet disconnect")
        self.status.update(state="ready", host=PUBLIC)
        with self.assertRaises(Denied):
            self.call(key, "provision")
        self.status["host"] = "100.64.1.8"
        self.assertEqual(self.call(key, "provision")["network"], "tailnet")
        self.assertFalse(self.writes)
        self.status = dict(state="terminated")
        self.call(key, "tailnet disconnect")
        self.assertIsNone(self.secret)

    def test_failed_join_stops_without_public_grant(self):
        key = self.start_worker(private=True)
        self.enroll()
        self.assertEqual(self.enroll(failed=True)["state"], "ok")
        with self.assertRaisesRegex(Denied, "Tailnet enrollment failed"):
            self.call(key, "provision")
        self.assertEqual(self.calls[-1], ("aaa", "stop"))
        self.assertFalse(self.writes)
        self.assertEqual(self.reads, 1)

    def test_enrollment_requires_the_current_stack(self):
        self.start_worker(private=True)
        for self.mismatch in ("sg-aaa", "lt-aaa", "aaa", INSTANCE):
            with self.assertRaisesRegex(Denied, "Worker identity mismatch"):
                self.enroll()
        self.assertEqual(self.reads, 0)
        self.assertFalse(self.issued)

    def test_public_endpoint(self):
        key = self.ready()
        self.status["host"] = "18.9.3.1"
        with self.assertRaises(Denied):
            self.call(key, "provision")
        self.assertFalse(self.writes)
        self.status["host"] = PUBLIC
        self.assertEqual(self.call(key, "provision")["host"], PUBLIC)
        self.assertEqual(self.writes, ["AuthorizeSecurityGroupIngress"])
        self.assertEqual(self.issued[-1], dict(type="user", key=key, instance=INSTANCE))

    def test_firewall(self):
        key = self.ready()
        self.call(key, "provision")
        self.call(key, "provision")
        self.assertEqual(self.writes, ["AuthorizeSecurityGroupIngress"])
        self.rules[IP + "/32"] = int(time.time()) + 300
        self.call(key, "provision")
        self.assertEqual(self.writes[-1], "UpdateSecurityGroupRuleDescriptionsIngress")
        self.rules[IP + "/32"] = 1
        self.invoke({"project": "aaa"}, "sweep")
        self.assertEqual(self.writes[-1], "RevokeSecurityGroupIngress")
        self.rules["0.0.0.0/0"] = int(time.time()) + 900
        with self.assertRaisesRegex(Denied, "Unexpected worker ingress"):
            self.call(key, "provision")

    def test_revocation_serializes_with_certificate_issuance(self):
        owner = self.ready()
        agent = public()
        self.login(agent)

        def revoke():
            self.call(owner, "keys revoke", target=fingerprint(agent))

        # Run a second Lambda midway through a real sign request. The lock must
        # protect this window and be released by the time provision returns.
        def during_sign():
            with self.assertRaisesRegex(Denied, "State changed"):
                revoke()

        self.before_sign = during_sign
        self.assertEqual(self.call(agent, "provision")["state"], "ready")
        self.assertEqual(self.issued[-1]["key"], agent)
        revoke()
        self.assertEqual(self.call(agent, "provision")["state"], "revoked")
        self.assertEqual(len(self.issued), 2)
