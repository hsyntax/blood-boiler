"""AWS adapters for the Blood gateway. Trust the Lambda invocation ARN, never a client tenant field."""
import ipaddress
import json
import os
import secrets
import time
from functools import lru_cache

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

from accounts import Accounts, Store, Denied, require
from fleet import Fleet


@lru_cache
def client(name):
    # No implicit repetition of non-idempotent actions such as OTP sends.
    return boto3.client(name, config=Config(connect_timeout=3, read_timeout=30,
                        retries={"total_max_attempts": 1}))


def invoke(function, payload):
    response = client("lambda").invoke(FunctionName=function, Payload=json.dumps(payload).encode())
    require("FunctionError" not in response, "Service unavailable")
    return json.load(response["Payload"])


class AWS:
    @property
    def ec2(self):
        return client("ec2")

    def controller(self, stack, action):
        # The controller serializes calls. Only retry a definite refusal before invocation.
        for attempt in range(7):
            try:
                reply = invoke(stack["controller"], {"action": action})
                break
            except ClientError as exc:
                if exc.response["Error"]["Code"] != "TooManyRequestsException" or attempt == 6:
                    raise
                time.sleep((100 + secrets.randbelow(100)) * 2 ** attempt / 1000)
        require(reply["state"] in ("starting", "ready", "draining", "terminated"), "Worker unavailable")
        return reply

    def proof(self, stack, instance):
        path = f"enroll/{stack['worker_role_id']}:{instance}/host"
        pub = client("s3").get_object(Bucket=stack["bucket"], Key=path)["Body"].read(512)
        return " ".join(pub.decode().split()[:2])

    def public_ip(self, stack, instance):
        info = self.ec2.describe_instances(InstanceIds=[instance])["Reservations"][0]["Instances"][0]
        tags = {t["Key"]: t["Value"] for t in info["Tags"]}
        require(info["State"]["Name"] == "running" and tags.get("Project") == stack["project"]
                and tags.get("Role") == "worker" and tags.get("aws:ec2launchtemplate:id") == stack["template"]
                and [g["GroupId"] for g in info["SecurityGroups"]] == [stack["group"]])
        ip = ipaddress.IPv4Address(info["PublicIpAddress"])
        require(ip.is_global)
        return str(ip)

    def issue(self, kind, instance, key):
        return invoke(os.environ["SIGNER"], dict(type=kind, instance=instance, key=key))

    def mac(self, challenge, kid, code):
        message = f"boiler-v1/{challenge}/{kid}/{code}".encode()
        return client("kms").generate_mac(KeyId=os.environ["OTP_KEY"], Message=message,
                                         MacAlgorithm="HMAC_SHA_256")["Mac"].hex()

    def send(self, email, code, kid):
        body = (f"Your Boiler code is {code}. It expires in five minutes.\n\n"
                f"Using it grants an SSH key access to your account and builds.\n"
                f"Key ID {kid}\nIf you did not request this, ignore this email.")
        client("ses").send_email(Source=os.environ["FROM_EMAIL"], Destination={"ToAddresses": [email]},
            Message={"Subject": {"Data": "Register a Boiler SSH key"}, "Body": {"Text": {"Data": body}}})

    def save_key(self, uid, secret):
        name = f"{os.environ['PREFIX']}/tailnet/{uid}/{secrets.token_hex(16)}"
        return client("secretsmanager").create_secret(Name=name, SecretString=secret)["ARN"]

    def read_key(self, arn):
        return client("secretsmanager").get_secret_value(SecretId=arn)["SecretString"]

    def remove_key(self, arn):
        client("secretsmanager").delete_secret(SecretId=arn, ForceDeleteWithoutRecovery=True)


def services():
    store = Store(client("dynamodb"), os.environ["TABLE"])
    aws = AWS()
    pool = json.loads(store.get("pool")["config"])
    return Accounts(store, aws.mac, aws.send), Fleet(store, aws, pool, int(os.environ["PRICE"]),
                                                    int(os.environ["QUOTA"]))


def handler(event, context):
    try:
        accounts, fleet = services()
        now = int(time.time())
        arn = context.invoked_function_arn.split(":")
        if len(arn) == 8:
            # Only tenant-specific qualified ARNs are granted to the worker roles.
            return fleet.enroll(arn[-1], event, now)
        require(len(arn) == 7)
        result = accounts.authenticate(event, now)
        if isinstance(result, dict):
            return result
        return fleet.request(result, event, now)
    except Denied as exc:
        return dict(state="error", message=str(exc))
    except Exception as exc:
        # AWS errors can include verification codes, key material or customer addresses.
        print("Boiler request failed", context.aws_request_id, type(exc).__name__)
        return dict(state="error", message="Service unavailable")


def sweep(event, context):
    _, fleet = services()
    project = event["project"]
    tenant = fleet.db.get("tenant/" + project)
    if tenant:
        fleet.request(tenant["account"], {"action": "sweep"}, int(time.time()))
