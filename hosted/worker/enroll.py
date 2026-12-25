#!/usr/bin/python3 -I
"""First boot only. Complete enrollment before accepting any builds."""
from contextlib import suppress
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

import boto3
from botocore.config import Config


def run(*argv):
    return subprocess.check_output(argv, text=True, stderr=subprocess.DEVNULL).strip()


def join(key, instance):
    if not re.fullmatch(r"tskey-auth-[A-Za-z0-9_-]{10,256}", key):
        raise ValueError("Missing tailnet key")
    run("systemctl", "start", "tailscaled")
    try:
        with tempfile.NamedTemporaryFile(dir="/run", mode="w") as secret:
            secret.write(key)
            secret.flush()
            run("tailscale", "up", "--timeout=60s", "--auth-key=file:" + secret.name,
                "--hostname=boiler-" + instance, "--accept-dns=false", "--accept-routes=false",
                "--advertise-tags=tag:boiler", "--ssh=false")
        status = json.loads(run("tailscale", "status", "--json"))
        host = ipaddress.IPv4Address(run("tailscale", "ip", "-4"))
        if (status["BackendState"] != "Running" or "tag:boiler" not in status["Self"].get("Tags", [])
                or host not in ipaddress.IPv4Network("100.64.0.0/10")):
            raise ValueError("Tailscale enrollment failed")
        return str(host)
    except Exception:
        with suppress(subprocess.CalledProcessError):
            run("tailscale", "logout")
        raise


def main():
    os.umask(0o077)
    instance = Path("/var/lib/cloud/data/instance-id").read_text().strip()
    if not re.fullmatch(r"i-[0-9a-f]{17}", instance):
        raise ValueError("Invalid instance")
    path = Path("/etc/boiler")
    path.mkdir(mode=0o755, exist_ok=True)
    path.chmod(0o755)
    run("ssh-keygen", "-q", "-N", "", "-t", "ed25519", "-f", str(path / "host"))
    pub = " ".join((path / "host.pub").read_text().split()[:2])
    caller = boto3.client("sts", region_name=os.environ["AWS_REGION"]).get_caller_identity()["UserId"]
    if not caller.endswith(":" + instance):
        raise RuntimeError("Wrong worker identity")
    run("/usr/local/bin/aws", "s3api", "put-object", "--bucket", os.environ["BLOOD_CACHE_BUCKET"],
        "--key", f"enroll/{caller}/host", "--body", str(path / "host.pub"), "--if-none-match", "*")
    client = boto3.client("lambda", region_name=os.environ["AWS_REGION"],
                          config=Config(retries={"mode": "standard", "max_attempts": 4}))
    response = client.invoke(FunctionName=os.environ["BLOOD_ENROLLMENT_FUNCTION"],
                             Payload=json.dumps({"instance": instance, "key": pub}).encode())
    data = json.load(response["Payload"])
    if "FunctionError" in response or data.get("state") != "ok" or data.get("instance") != instance:
        raise RuntimeError("Worker enrollment denied")
    if data["network"] == "tailnet":
        try:
            host = join(data.pop("secret"), instance)
        except Exception:
            # Never include the key, command output or daemon diagnostics in this report.
            with suppress(Exception):
                client.invoke(FunctionName=os.environ["BLOOD_ENROLLMENT_FUNCTION"],
                              Payload=json.dumps({"instance": instance, "key": pub, "failed": True}).encode())
            raise
        listen = host
    elif data["network"] == "public":
        host = str(ipaddress.IPv4Address(data["host"]))
        listen = "0.0.0.0"
    else:
        raise ValueError("Unknown worker network")
    (path / "host-cert.pub").write_text(data["certificate"] + "\n")
    (path / "users.pub").write_text(data["user_ca"] + "\n")
    (path / "principals").write_text(instance + "\n")
    for name in ("users.pub", "principals"):
        (path / name).chmod(0o644)
    (path / "sshd_config").write_text(f"""ListenAddress {listen}
Port 22
HostKey /etc/boiler/host
HostCertificate /etc/boiler/host-cert.pub
TrustedUserCAKeys /etc/boiler/users.pub
AuthorizedPrincipalsFile /etc/boiler/principals
AuthorizedKeysFile none
AllowUsers builder
AuthenticationMethods publickey
PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
PermitUserRC no
PermitTTY no
DisableForwarding yes
ForceCommand /usr/local/bin/boiler-command
""")
    Path("/etc/systemd/system/boiler-sshd.service").write_text("""[Unit]
After=network-online.target
[Service]
RuntimeDirectory=sshd
RuntimeDirectoryMode=0755
ExecStart=/usr/sbin/sshd -D -e -f /etc/boiler/sshd_config
Restart=on-failure
""")
    run("systemctl", "daemon-reload")
    run("systemctl", "start", "boiler-sshd")
    with open("/etc/blood-worker.env", "a") as env:
        env.write(f"BLOOD_HOST={host}\n")


if __name__ == "__main__":
    main()
