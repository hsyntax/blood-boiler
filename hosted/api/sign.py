"""Separate Lambda function and IAM role with exclusive access to the two SSH CAs."""
import json
import os
import re
import secrets
import time

import boto3
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.serialization import (
    Encoding, PrivateFormat, PublicFormat, NoEncryption, load_ssh_public_key,
    load_ssh_private_key, SSHCertificateBuilder, SSHCertificateType,
)


def ca(vault, name):
    try:
        pem = vault.get_secret_value(SecretId=name)["SecretString"]
    except vault.exceptions.ResourceNotFoundException:
        pem = Ed25519PrivateKey.generate().private_bytes(
            Encoding.PEM, PrivateFormat.OpenSSH, NoEncryption()).decode()
        try:
            vault.create_secret(Name=name, SecretString=pem)
        except vault.exceptions.ResourceExistsException:
            pem = vault.get_secret_value(SecretId=name)["SecretString"]
    return load_ssh_private_key(pem.encode(), password=None)


def issue(event, user_ca, host_ca, now):
    instance = event["instance"]
    if not re.fullmatch("i-[a-f0-9]{17}", instance) or event["type"] not in ("host", "user"):
        raise ValueError("Invalid certificate request")
    host = event["type"] == "host"
    public = load_ssh_public_key(event["key"].encode())
    if not isinstance(public, Ed25519PublicKey):
        raise ValueError("Expected Ed25519")
    certificate = (SSHCertificateBuilder().public_key(public).serial(secrets.randbits(64))
        .type(SSHCertificateType.HOST if host else SSHCertificateType.USER)
        .key_id(instance.encode()).valid_principals([instance.encode()])
        .valid_after(now - 60).valid_before(now + (7 * 3600 if host else 900))
        .sign(host_ca if host else user_ca))
    authority = (user_ca if host else host_ca).public_key().public_bytes(Encoding.OpenSSH, PublicFormat.OpenSSH)
    return {"certificate": certificate.public_bytes().decode(),
            "user_ca" if host else "host_ca": authority.decode()}


def handler(event, context):
    vault = boto3.client("secretsmanager")
    prefix = os.environ["PREFIX"] + "/ca/"
    return issue(event, ca(vault, prefix + "user"), ca(vault, prefix + "host"), int(time.time()))
