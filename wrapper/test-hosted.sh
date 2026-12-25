#!/usr/bin/env bash
# Exercise the shims against OpenSSH and real user + host certificates.
# The fixture supplies a gateway reply and remaps the worker to localhost.
set -euo pipefail
cd "$(dirname "$0")/.."
sandbox=$(mktemp -d /tmp/boiler-ssh.XXXXXXXX)
cleanup() {
    if [[ -n ${daemon:-} ]]; then kill "$daemon" 2>/dev/null || true; wait "$daemon" || true; fi
    rm -rf -- "$sandbox"
}
trap cleanup EXIT
export BLOOD_REAL=${BLOOD_REAL:-$HOME/.blood/bin/blood} CARGO_REAL=${CARGO_REAL:-$HOME/.cargo/bin/cargo}
export BOILER_REMOTE=never
mkdir -p "$sandbox/bin" "$sandbox/server/cargo/bin"
(cd worker && "$BLOOD_REAL" build --dev worker.main -o "$sandbox/worker")
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/blood")
cp "$sandbox/bin/"{blood,cargo}
for proxy in cargo rustup rustc rustdoc; do
    ln -s "$(dirname "$CARGO_REAL")/$proxy" "$sandbox/server/cargo/bin/$proxy"
done

cp hosted/worker/command.py "$sandbox/"
cd "$sandbox"
for key in identity user_ca host host_ca; do ssh-keygen -q -N '' -t ed25519 -f "$key"; done
instance=i-0123456789abcdef0
ssh-keygen -q -s user_ca -O clear -I test -n "$instance" -V -1m:+3m identity.pub
ssh-keygen -q -s host_ca -I test -h -n "$instance" -V -1m:+3m host.pub
mv identity-cert.pub client.crt
echo "$instance" > principals
printf '@cert-authority %s %s\n' "$instance" "$(cat host_ca.pub)" > known-hosts
jq -n --arg instance "$instance" --arg cert "$(cat client.crt)" --arg ca "$(cat host_ca.pub)" \
    '{state:"ready", host:"100.64.1.2", instance:$instance, certificate:$cert, host_ca:$ca, network:"tailnet"}' > good.json

cat > serve <<'SCRIPT'
#!/usr/bin/python3 -I
import os
from pathlib import Path
import runpy

root = Path(__file__).parent
worker = str(root / "worker")
server = str(root / "server")
os.environ["BLOOD_BOILER_ROOT"] = server
line = os.environ.get("SSH_ORIGINAL_COMMAND", "")
with (root / "commands").open("a") as log:
    print(line, file=log)
# Validate the actual command with the production allowlist, substituting
# only filesystem locations for this unprivileged loopback.
parse = runpy.run_path(str(root / "command.py"))["command"]
try:
    argv, settings = parse(line.replace(worker, "/usr/local/bin/blood-worker").replace(server, "/srv/blood"))
except ValueError:
    raise SystemExit("Unsupported Boiler operation")
def local(s):
    return s.replace("/usr/local/bin/blood-worker", worker).replace("/srv/blood", server)
argv = list(map(local, argv))
os.execve(argv[0], argv, dict(os.environ, **{k: local(v) for k,v in settings.items()}))
SCRIPT
chmod +x serve
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
cat > sshd_config <<CONFIG
ListenAddress 127.0.0.1
Port $port
PidFile $sandbox/pid
AllowUsers $(id -un)
HostKey $sandbox/host
HostCertificate $sandbox/host-cert.pub
TrustedUserCAKeys $sandbox/user_ca.pub
AuthorizedPrincipalsFile $sandbox/principals
AuthorizedKeysFile none
StrictModes no
AuthenticationMethods publickey
PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
DisableForwarding yes
PermitUserRC no
SetEnv BLOOD_REAL=$BLOOD_REAL
ForceCommand $sandbox/serve
CONFIG
/usr/sbin/sshd -D -e -f "$sandbox/sshd_config" >daemon.log 2>&1 &
daemon=$!
for _ in {1..100}; do [[ -s pid ]] && break; sleep 0.05; done
[[ -s pid ]] || { cat daemon.log; exit 1; }
export FIXTURE="$sandbox" FIXTURE_PORT="$port"
cat > bin/ssh <<'SCRIPT'
#!/bin/sh
set -eu
if [ "$1" = "-T" ]; then
    case "$*" in
        *"boiler@example.test provision --json") cat "$FIXTURE/reply"; exit 0 ;;
        *) exit 1 ;;
    esac
fi
test "$1" = "-F"
exec /usr/bin/ssh -p "$FIXTURE_PORT" -o HostName=127.0.0.1 -l "$(id -un)" "$@"
SCRIPT
chmod +x bin/ssh
export BOILER_GATEWAY=example.test BOILER_IDENTITY=$sandbox/identity PATH="$sandbox/bin:$PATH"
export BLOOD_BOILER_ROOT=$sandbox/server BLOOD_WORKER=$sandbox/worker BOILER_REMOTE=auto
git init -q client
cd client
echo 'Package { name: "probe" }' > package.blood
echo 'namespace probe; pub fn main() -> u8 { 0 }' > main.blood

# Both an untrusted instance and a public endpoint in tailnet mode must
# fail before reserve, without replaying a successful local check.
for bad in '.instance="i-00000000000000000"' '.host="54.2.3.4"' '.state="error"'; do
    jq "$bad" ../good.json > ../reply
    if blood check; then exit 1; fi
    test ! -e ../commands
done
jq --arg wrong_ca "$(cat ../user_ca.pub)" '.host_ca=$wrong_ca' ../good.json > ../reply
if blood check; then exit 1; fi
test ! -e ../commands
cp ../good.json ../reply
export BOILER_REMOTE=always
blood build --dev probe.main -o "$sandbox/result"
"$sandbox/result"
mkdir src
printf '[package]\nname="smoke"\nversion="0.1.0"\nedition="2021"\n' > Cargo.toml
echo 'fn main() { println!("hosted"); }' > src/main.rs
"$CARGO_REAL" generate-lockfile --offline
jq '.network="public"|.host="54.2.3.4"' ../good.json > ../reply
cargo build --locked
test "$(target/debug/smoke)" = hosted
# One accepted login per build even across multiple uploads and downloads.
test "$(grep -c 'Accepted publickey' ../daemon.log)" = 2
# Even an authenticated certificate cannot run arbitrary gateway/worker commands.
if /usr/bin/ssh -F /dev/null -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o HostKeyAlias="$instance" -o UserKnownHostsFile=../known-hosts -o StrictHostKeyChecking=yes \
    -i ../identity -o CertificateFile=../client.crt 127.0.0.1 'whoami' 2>../refusal; then exit 1; fi
grep -q 'Unsupported Boiler operation' ../refusal
test -z "$(ls -A ../server/jobs)"
echo 'Hosted SSH loopback passed'
