"""Atomic account enrollment. Only the authenticated SSH key can redeem a challenge."""
import base64
import hashlib
import re
import secrets

from boto3.dynamodb.types import TypeSerializer, TypeDeserializer
from botocore.exceptions import ClientError


class Denied(Exception):
    """Safe to return to the SSH caller."""


def require(condition, message="Access denied"):
    if not condition:
        raise Denied(message)


def fingerprint(key):
    require(isinstance(key, str) and re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/]{68}", key), "Invalid key")
    raw = base64.b64decode(key.split()[1], validate=True)
    require(raw.startswith(b"\0\0\0\x0bssh-ed25519\0\0\0 "))
    return hashlib.sha256(raw).hexdigest()


def encode(obj):
    return {k: TypeSerializer().serialize(v) for k, v in obj.items()}


def decode(obj):
    return {k: TypeDeserializer().deserialize(v) for k, v in obj.items()}


class Store:
    def __init__(self, db, table):
        self.db, self.table = db, table

    def get(self, name):
        return decode(self.db.get_item(TableName=self.table, Key=encode({"id": name}),
                                       ConsistentRead=True).get("Item", {}))

    def put(self, name, obj, version=None):
        # Returning operations lets callers bind multiple uniqueness checks in one commit.
        spec = {"TableName": self.table, "Item": encode(dict(obj, id=name, rev=(version or 0) + 1))}
        if version is None:
            spec["ConditionExpression"] = "attribute_not_exists(id)"
        else:
            spec.update(ConditionExpression="rev = :v", ExpressionAttributeValues=encode({":v": version}))
        return {"Put": spec}

    def save(self, *actions):
        try:
            self.db.transact_write_items(TransactItems=list(actions))
        except ClientError as exc:
            if exc.response["Error"]["Code"] == "TransactionCanceledException":
                raise Denied("State changed, retry the operation") from None
            raise

    def limit(self, group, value, maximum, now, window=600):
        # Fixed windows so expired rows never need to disappear before another attempt.
        name = f"rate/{group}/{now // window}/" + hashlib.sha256(value.encode()).hexdigest()
        try:
            self.db.update_item(TableName=self.table, Key=encode({"id": name}),
                UpdateExpression="SET expires = :exp ADD attempts :one",
                ConditionExpression="attribute_not_exists(attempts) OR attempts < :max",
                ExpressionAttributeValues=encode({":exp": now + 2 * window, ":one": 1, ":max": maximum}))
        except ClientError as exc:
            if exc.response["Error"]["Code"] == "ConditionalCheckFailedException":
                raise Denied("Rate limit reached, try again later") from None
            raise


class Accounts:
    def __init__(self, store, mac, send):
        self.store, self.mac, self.send = store, mac, send

    def start(self, email, ip, kid, now):
        require(isinstance(email, str) and email.isascii() and len(email) <= 254
                and re.fullmatch(r"[\w.+-]{1,64}@[\w-]+(?:\.[\w-]+)+", email),
                "Invalid email address")
        email = email.lower()
        for field, value, limit in (("ip", ip, 20), ("email", email, 5), ("key", kid, 5)):
            self.store.limit(field, value, limit, now)
        challenge = secrets.token_hex(16)
        code = f"{secrets.randbelow(100000000):08d}"
        proof = self.mac(challenge, kid, code)
        self.store.save(self.store.put("otp/" + challenge, dict(email=email, key=kid,
            proof=proof, expires=now + 300, attempts=0)))
        self.send(email, code, kid)
        return dict(state="challenge", challenge=challenge)

    def finish(self, challenge, code, kid, now):
        bad = "Invalid or expired verification code"
        require(re.fullmatch("[0-9a-f]{32}", challenge) and re.fullmatch("[0-9]{8}", code), bad)
        name = "otp/" + challenge
        state = self.store.get(name)
        require(state and state["key"] == kid and state["expires"] > now and state["attempts"] < 5, bad)
        # Reserve an attempt before the KMS call, including under simultaneous guesses.
        state["attempts"] += 1
        self.store.save(self.store.put(name, state, state["rev"]))
        state["rev"] += 1
        if not secrets.compare_digest(state["proof"], self.mac(challenge, kid, code)):
            raise Denied(bad)
        email = state["email"]
        ops = [{"Delete": {"TableName": self.store.table, "Key": encode({"id": name}),
                "ConditionExpression": "rev = :v AND expires > :now AND attempts <= :limit",
                "ExpressionAttributeValues": encode({":v": state["rev"], ":now": now, ":limit": 5})}}]
        return self.register("email/" + email, {"email": email}, kid, now, ops)

    def register(self, principal, identity, kid, now, ops):
        existing = self.store.get(principal)
        if existing:
            uid, role = existing["account"], "agent"
            user = self.store.get("user/" + uid)
            require(user.get("active") and len(user["keys"]) < 64, "Account unavailable or key limit reached")
        else:
            uid, role = secrets.token_hex(16), "owner"
            user = dict(active=True, created=now, **identity, keys=[], network="public")
            ops.append(self.store.put(principal, dict(account=uid)))
        user["keys"].append(kid)
        self.store.save(*ops, self.store.put("user/" + uid, user, user.get("rev")),
            self.store.put("key/" + kid, dict(account=uid, role=role, created=now)))
        return dict(state="ok", account=uid, role=role, key=kid)

    def authenticate(self, request, now):
        kid = fingerprint(request["key"])
        key = self.store.get("key/" + kid)
        action = request["action"]
        if not key:
            if action == "whoami":
                trusted = request.get("trusted_peer")
                if trusted:
                    require(re.fullmatch(r"[A-Za-z0-9_-]+/[0-9]+", trusted))
                    return self.register("tailscale/" + trusted, {"tailscale": trusted}, kid, now, [])
                return dict(state="unknown")
            if action == "login start":
                return self.start(request["email"], request["ip"], kid, now)
            if action == "login finish":
                return self.finish(request["challenge"], request["code"], kid, now)
            raise Denied("Register this SSH key first")
        uid = key["account"]
        user = self.store.get("user/" + uid)
        if key.get("revoked") or not user.get("active"):
            return dict(state="revoked")
        owner = key["role"] == "owner"
        if action == "whoami":
            return dict(state="ok", account=uid, role=key["role"], key=kid)
        require(owner or action in ("status", "usage", "provision"))
        if action == "keys list":
            keys = []
            for target in user["keys"]:
                entry = self.store.get("key/" + target)
                keys.append(dict(key=target, role=entry["role"], revoked=bool(entry.get("revoked")),
                                 created=int(entry["created"])))
            return dict(state="ok", keys=keys)
        if action in ("keys revoke", "keys approve"):
            target = request["target"]
            require(target in user["keys"] and target != kid, "Choose another key in your account")
            other = self.store.get("key/" + target)
            require(other["account"] == uid and not other.get("revoked"))
            if action == "keys approve":
                other["role"] = "owner"
            else:
                other["revoked"] = now
            # Serialize owner changes to prevent concurrent mutual revocations.
            caller = {"ConditionCheck": {"TableName": self.store.table,
                       "Key": encode({"id": "key/" + kid}),
                       "ConditionExpression": "rev = :rev AND attribute_not_exists(revoked)",
                       "ExpressionAttributeValues": encode({":rev": key["rev"]})}}
            self.store.save(caller, self.store.put("user/" + uid, user, user["rev"]),
                            self.store.put("key/" + target, other, other["rev"]))
            return dict(state="ok")
        require(action in ("status", "usage", "provision", "stop", "tailnet status",
                           "tailnet connect", "tailnet disconnect"))
        return uid
