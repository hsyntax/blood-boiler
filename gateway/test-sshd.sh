#!/usr/bin/env bash
# Use the local unprivileged account and a loopback-only sshd. The key file
# is exactly the output of the real helper. Only the API transport is mocked.
set -euo pipefail
cd "$(dirname "$0")"
test "$(id -u)" != 0 || { echo 'Run as a regular user.' >&2; exit 1; }
export BOILER_REMOTE=never
blood=${BLOOD_REAL:-$HOME/.blood/bin/blood}
d=$(mktemp -d /tmp/boiler-gateway.XXXXXXXX)
pid=
api_pid=
cleanup() {
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    if [[ -n $api_pid ]]; then kill "$api_pid" 2>/dev/null || true; wait "$api_pid" || true; fi
    rm -rf -- "$d"
}
trap cleanup EXIT
cp -R src package.blood package.lock workspace.blood "$d"
cp sshd_config "$d/config"
cd "$d"
sed -i "s|/run/boiler-api.sock|$d/api.sock|" src/socket.blood
"$blood" pkg fetch --offline
"$blood" build --dev gateway.main -o "$d/gateway"
ssh-keygen -q -t ed25519 -N '' -f host
ssh-keygen -q -t ed25519 -N '' -f client
read -r type key _ <client.pub
./gateway authorize "$type" "$key" >authorized
if ./gateway authorize "$type" "$key invalid"; then exit 1; fi
echo unknown >role
cat >api.py <<'PY'
import json
import socket
from pathlib import Path

here = Path(__file__).parent

def handle(r):
    assert r["ip"] == "127.0.0.1" and not r["trusted_peer"]
    assert r["key"] == " ".join((here / "client.pub").read_text().split()[:2])
    role = (here / "role").read_text().strip()
    answer = {"state": "ok"}
    if r["action"] == "whoami":
        if role in ("unknown", "revoked"):
            answer["state"] = role
        else:
            answer.update(role=role, account="f"*32)
    elif r["action"] == "login start":
        assert role == "unknown" and r["email"] == "user@example.org"
        assert not r["target"] and not r["secret"]
        answer = {"state":"challenge", "challenge":"a"*32}
    elif r["action"] == "login finish":
        assert role == "unknown" and r["challenge"] == "a"*32
        if r["code"] == "12345678":
            (here / "role").write_text("owner")
            answer.update(role="owner", account="f"*32)
        else:
            answer = {"state":"error", "message":"bad code"}
    elif r["action"] == "tailnet connect":
        assert role == "owner" and r["secret"] == "fixture-secret"
    elif r["action"] == "provision":
        assert role in ("agent", "owner")
        answer["state"] = "starting"
    else:
        (here / "unexpected").touch()
        raise AssertionError()
    return answer

with socket.socket(socket.AF_UNIX) as server:
    server.bind(str(here / "api.sock"))
    server.listen()
    while True:
        conn, _ = server.accept()
        with conn:
            conn.settimeout(5)
            # Read up to EOF before replying, as the systemd socket service does.
            with conn.makefile("rb") as stream:
                data = stream.read(8193)
            assert len(data) <= 8192
            message = json.loads(data)
            assert message["destination"] == "127.0.0.1"
            reply = json.dumps(handle(message["request"])).encode()
            if (here / "oversize").exists():
                reply = reply.ljust(65536)
            conn.sendall(reply)
PY
python3 api.py &
api_pid=$!
for i in {1..100}; do
    if [[ -S api.sock ]]; then break; fi
    sleep 0.05
done
test -S api.sock
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
echo "[127.0.0.1]:$port $(cat host.pub)" >known_hosts
# sshd runs as us and cannot run a root-owned AuthorizedKeysCommand. The
# ephemeral /tmp directory holds generated keys and the restricted test user.
# Run the fixed command through the deployed account's /bin/sh. Other login
# shells may exec the last command, masking terminal process-group bugs.
sed -i -e "s|^Port .*|Port $port|" -e "s|^HostKey .*|HostKey $d/host|" \
    -e "s|^PidFile .*|PidFile $d/sshd.pid|" -e "s|^AllowUsers .*|AllowUsers $(id -un)|" \
    -e '/^AuthorizedKeysCommand/d' -e "s|^AuthorizedKeysFile .*|AuthorizedKeysFile $d/authorized|" \
    -e 's|^UsePAM yes|UsePAM no|' -e "s|/usr/local/bin/boiler-gateway|$d/gateway|" config
sed -i "s|^ForceCommand \\(.*\\)$|ForceCommand /bin/sh -c '\\1'|" config
printf 'ListenAddress 127.0.0.1\nStrictModes no\n' >>config
/usr/sbin/sshd -D -f "$d/config" -E "$d/log" &
pid=$!
for i in {1..100}; do
    if [[ -s sshd.pid ]]; then break; fi
    sleep 0.05
done
test -s sshd.pid || { cat log; exit 1; }
client=(ssh -F /dev/null -p "$port" -i "$d/client" -o BatchMode=yes -o IdentitiesOnly=yes
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$d/known_hosts")
remote() { "${client[@]}" -T 127.0.0.1 "$@"; }
denied() { if remote "$@" >response; then exit 1; fi; grep -q '"error"' response; }

denied provision --json
denied 'status; id --json'
remote login start --json <<<'{"email":"user@example.org","key":"other","ip":"127.0.0.2","destination":"127.0.0.3","trusted_peer":"forged/42","target":"admin"}' | grep -q challenge
denied login finish --json <<<'{"challenge":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","code":"00000000"}'
remote login finish --json <<<'{"challenge":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","code":"12345678"}' | grep -q owner
remote tailnet connect --json <<<'{"secret":"fixture-secret"}' | grep -q '"ok"'
touch oversize
denied whoami --json
rm oversize
echo agent >role
remote provision --json | grep -q starting
denied keys list --json
denied stop --json
denied tailnet connect --json </dev/null
echo revoked >role
denied login start --json </dev/null
denied provision --json
test ! -f unexpected
echo unknown >role
python3 - "${client[@]}" <<'PY'
import os
import select
import subprocess
import sys

def session(command, answers, expected):
    with subprocess.Popen(sys.argv[1:] + ["-tt", "127.0.0.1"] + command, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as p:
        data = b""
        try:
            for prompt, answer in answers:
                while prompt not in data:
                    assert select.select([p.stdout], [], [], 10)[0], data
                    chunk = os.read(p.stdout.fileno(), 4096)
                    assert chunk, data
                    data += chunk
                p.stdin.write(answer + b"\n")
                p.stdin.flush()
            data += p.communicate(timeout=10)[0]
            assert p.returncode == 0 and expected in data, data
            for _, answer in answers:
                assert answer not in data
        finally:
            if p.poll() is None:
                p.kill()

session([], [(b"Email (hidden)", b"user@example.org"), (b"verification code", b"12345678")], b"owner")
session(["tailnet", "connect"], [(b"auth key >", b"fixture-secret")], b'"ok"')
PY
echo 'Gateway login, agent permissions, hidden prompts and revocation passed over OpenSSH.'
