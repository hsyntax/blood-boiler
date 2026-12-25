"""Bind accounts permanently to isolated stacks and admit connections to the current lease."""
from contextlib import contextmanager
import ipaddress
import re
import secrets

from botocore.exceptions import ClientError
from accounts import Denied, encode, fingerprint, require

TAILNET = ipaddress.IPv4Network("100.64.0.0/10")


@contextmanager
def exclusive(store, account, now):
    # Longer than the API Lambda's hard timeout. A crashed invocation cannot hold the lock forever.
    token = secrets.token_hex(16)
    name = "lock/" + account
    try:
        store.db.put_item(TableName=store.table, Item=encode(dict(id=name, expires=now + 100, token=token)),
                          ConditionExpression="attribute_not_exists(id) OR expires < :now",
                          ExpressionAttributeValues=encode({":now": now}))
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ConditionalCheckFailedException":
            raise Denied("Account busy") from None
        raise
    try:
        yield
    finally:
        store.db.delete_item(TableName=store.table, Key=encode({"id": name}),
                             ConditionExpression="#t = :token", ExpressionAttributeNames={"#t": "token"},
                             ExpressionAttributeValues=encode({":token": token}))


def firewall(ec2, group, now, address=None, close=False):
    """Only manage single-source SSH rules. Unexpected ingress invalidates isolation."""
    rules = ec2.describe_security_groups(GroupIds=[group])["SecurityGroups"][0]["IpPermissions"]
    grant = None
    count = 0
    for rule in rules:
        require(rule["IpProtocol"] == "tcp" and rule["FromPort"] == rule["ToPort"] == 22
                and not any(rule.get(k) for k in ("UserIdGroupPairs", "Ipv6Ranges", "PrefixListIds")),
                "Unexpected worker ingress")
        for item in rule["IpRanges"]:
            expiry = re.fullmatch(r"boiler-(\d+)", item.get("Description", ""))
            require(expiry and item["CidrIp"].endswith("/32"), "Unknown worker ingress")
            cidr = item["CidrIp"]
            if close or int(expiry[1]) <= now:
                ec2.revoke_security_group_ingress(GroupId=group, IpProtocol="tcp",
                    FromPort=22, ToPort=22, CidrIp=cidr)
            else:
                count += 1
                if address and cidr == address + "/32":
                    grant = int(expiry[1])
    if not address or close or (grant and grant > now + 840):
        return
    require(grant or count < 16, "Too many active client addresses")
    require(ipaddress.IPv4Address(address).is_global, "Connect from a public IPv4 address")
    fn = ec2.update_security_group_rule_descriptions_ingress if grant else ec2.authorize_security_group_ingress
    fn(GroupId=group, IpPermissions=[dict(IpProtocol="tcp", FromPort=22, ToPort=22,
       IpRanges=[dict(CidrIp=address + "/32", Description=f"boiler-{now + 960}")])])


class Fleet:
    def __init__(self, store, aws, pool, rate=0, quota=0):
        self.db, self.aws, self.pool, self.rate, self.quota = store, aws, pool, rate, quota

    def tenant(self, uid, user, allocate):
        if "project" not in user:
            if not allocate:
                return None
            for project in sorted(self.pool):
                if self.db.get("tenant/" + project):
                    continue
                user["project"] = project
                try:
                    self.db.save(self.db.put("tenant/" + project, dict(account=uid, stack=self.pool[project])),
                                 self.db.put("user/" + uid, user, user["rev"]))
                    break
                except Denied:
                    # Another user may have claimed this stack between the read and commit.
                    if self.db.get("user/" + uid).get("project"):
                        raise
            else:
                raise Denied("No available worker stacks")
        name = user["project"]
        bound = self.db.get("tenant/" + name)
        require(name in self.pool and bound.get("account") == uid and bound["stack"] == self.pool[name],
                "Tenant configuration changed")
        return self.pool[name]

    def meter(self, uid, state, now):
        name = "usage/" + uid
        previous = self.db.get(name)
        total = int(previous.get("seconds", 0))
        instance = state.get("instance", "")
        amount = int(previous.get("microdollar_seconds", 0))
        ops = []
        if instance:
            born = int(state["born"])
            until = int(previous["until"]) if previous.get("instance") == instance else born
            now = max(now, until)
            if now > until:
                # Store the rate with each non-overlapping interval. Rate changes apply prospectively.
                total += now - until
                amount += self.rate * (now - until)
                ops.append(self.db.put(f"charge/{uid}/{instance}/{until}",
                            dict(account=uid, instance=instance, start=until, end=now, hourly=self.rate)))
        if ops or previous.get("instance", "") != instance:
            self.db.save(*ops, self.db.put(name, dict(instance=instance, seconds=total, until=now,
                          microdollar_seconds=amount), previous.get("rev")))
        return dict(state="ok", worker_seconds=total, estimated_usd_micros=amount // 3600,
                    hourly_usd_micros=self.rate, quota_seconds=self.quota)

    def request(self, uid, req, now):
        action = req["action"]
        try:
            with exclusive(self.db, uid, now):
                user = self.db.get("user/" + uid)
                if action != "sweep":
                    key = self.db.get("key/" + fingerprint(req["key"]))
                    require(key and key["account"] == uid and not key.get("revoked") and user["active"])
                    require(key["role"] == "owner" or action in ("status", "usage", "provision"))
                return self._dispatch(uid, user, req, now)
        except Denied as exc:
            if str(exc) == "Account busy" and action in ("provision", "sweep"):
                return dict(state="starting")
            raise

    def _dispatch(self, uid, user, req, now):
        action = req["action"]
        network = user["network"]
        if action == "tailnet status":
            return dict(state="ok", network=network)
        tenant = self.tenant(uid, user, action == "provision")
        status = self.aws.controller(tenant, "status") if tenant else {"state": "terminated"}
        stopped = status["state"] == "terminated"
        usage = self.meter(uid, status, now)
        if network == "tailnet" and status["state"] == "starting" and status.get("instance"):
            record = self.db.get("instance/" + status["instance"])
            if record.get("failed") and record.get("account") == uid:
                self.aws.controller(tenant, "stop")
                if action not in ("sweep", "stop"):
                    raise Denied("Tailnet enrollment failed")
                return dict(state="draining")
        if action == "usage":
            return usage
        if action == "status":
            return dict(state=status["state"], network=network, instance=status.get("instance", ""))
        if action in ("tailnet connect", "tailnet disconnect"):
            require(stopped, "Stop the worker before changing networks")
            if tenant:
                firewall(self.aws.ec2, tenant["group"], now, close=True)
            old = user.pop("secret_id", None)
            if action == "tailnet connect":
                secret = req["secret"]
                require(re.fullmatch(r"tskey-auth-[A-Za-z0-9_-]{10,256}", secret), "Expected a Tailscale auth key")
                user["secret_id"] = self.aws.save_key(uid, secret)
                user["network"] = "tailnet"
            else:
                user["network"] = "public"
            try:
                self.db.save(self.db.put("user/" + uid, user, user["rev"]))
            except Denied:
                if user.get("secret_id"):
                    self.aws.remove_key(user["secret_id"])
                raise
            if old:
                self.aws.remove_key(old)
            return dict(state="ok", network=user["network"])
        if not tenant:
            return dict(state="terminated")
        group = tenant["group"]
        exhausted = self.quota and usage["worker_seconds"] >= self.quota
        if action == "stop" or exhausted or not user["active"]:
            firewall(self.aws.ec2, group, now, close=True)
            result = self.aws.controller(tenant, "stop")
            if action == "provision":
                raise Denied("Worker quota exhausted")
            return dict(state=result["state"])
        if action == "sweep":
            firewall(self.aws.ec2, group, now, close=stopped or network == "tailnet")
            return dict(state="ok")
        require(action == "provision")
        if network == "public":
            require(ipaddress.IPv4Address(req["ip"]).is_global, "Connect from a public IPv4 address")
        if stopped:
            firewall(self.aws.ec2, group, now, close=True)
        result = self.aws.controller(tenant, "acquire")
        if result["state"] != "ready":
            return dict(state="draining" if result["state"] == "terminated" else result["state"])
        instance = result["instance"]
        enrolled = self.db.get("instance/" + instance)
        require(enrolled.get("account") == uid and enrolled["network"] == network, "Worker not enrolled")
        host = result["host"]
        if network == "public":
            require(host == self.aws.public_ip(tenant, instance), "Worker address mismatch")
            firewall(self.aws.ec2, group, now, address=req["ip"])
        else:
            require(ipaddress.IPv4Address(host) in TAILNET)
        credentials = self.aws.issue("user", instance, req["key"])
        return dict(state="ready", host=host, instance=instance, network=network, **credentials)

    def enroll(self, project, event, now):
        # The caller cannot choose the tenant. Its IAM role can invoke only its own alias.
        tenant = self.pool[project]
        uid = self.db.get("tenant/" + project)["account"]
        user = self.db.get("user/" + uid)
        require(user["active"] and self.tenant(uid, user, False) == tenant)
        instance = event["instance"]
        require(re.fullmatch("i-[0-9a-f]{17}", instance))
        state = self.aws.controller(tenant, "status")
        require(state["state"] == "starting" and state["instance"] == instance)
        fingerprint(event["key"])
        require(event["key"] == self.aws.proof(tenant, instance))
        if event.get("failed") is True:
            name = "instance/" + instance
            record = self.db.get(name)
            require(record.get("account") == uid and record["network"] == "tailnet")
            self.db.save(self.db.put(name, dict(record, failed=True), record["rev"]))
            return dict(state="ok")
        host = self.aws.public_ip(tenant, instance)
        result = dict(state="ok", instance=instance, network=user["network"],
                      **self.aws.issue("host", instance, event["key"]))
        # Consume enrollment before releasing a reusable secret. Any ambiguous failure
        # requires a fresh instance. Never return secrets during a heartbeat or retry.
        self.db.save(self.db.put("instance/" + instance,
                     dict(account=uid, network=user["network"], expires=now + 86400)))
        if user["network"] == "tailnet":
            result["secret"] = self.aws.read_key(user["secret_id"])
        else:
            result["host"] = host
        return result
