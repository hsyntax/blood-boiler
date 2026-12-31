#!/bin/sh
# Exercise the real OpenSSH mux and ProxyCommand with two simultaneous shims.
# The unprivileged sshd runs on stdio. No network listener or cloud access.
set -eu
cd "$(dirname "$0")/.."
runtime=/run/user/$(id -u)
test "$(stat -c '%u:%a' "$runtime")" = "$(id -u):700"
export GO_REAL="${GO_REAL:-$(command -v go)}"
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
sandbox=$(mktemp -d /tmp/boiler-mux.XXXXXXXX)
trap 'rm -rf -- "$sandbox"' EXIT
mkdir "$sandbox/bin" "$sandbox/server" "$sandbox/home"
(cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/go")
cd "$sandbox"
ssh-keygen -q -t ed25519 -N '' -f host
ssh-keygen -q -t ed25519 -N '' -f client
printf 'loopback %s\n' "$(cat host.pub)" > known_hosts
cat >sshd_config <<CONF
HostKey $sandbox/host
AuthorizedKeysFile $sandbox/client.pub
StrictModes no
AllowUsers $(id -un)
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
DisableForwarding yes
CONF
cat >ssh_config <<CONF
Host loopback
    User $(id -un)
    UserKnownHostsFile $sandbox/known_hosts
    StrictHostKeyChecking yes
    IdentityFile $sandbox/client
    IdentitiesOnly yes
    BatchMode yes
    ProxyCommand sh -c 'echo proxy >>$sandbox/proxies && exec /usr/sbin/sshd -i -f $sandbox/sshd_config'
CONF
cat > bin/tailscale <<'SH'
#!/bin/sh
set -eu
dir=$(dirname "$0")/..
if [ "$1" = whois ]; then
    printf '{"Node":{"StableID":"%s","Key":"local"}}\n' "$dir"
    exit 0
fi
test "$1" = ssh && test "$2" = builder@loopback
shift 2
case "$1" in
    -oControlPath=/run/user/*) echo "${1#*=}" > "$dir/socket" ;;
esac
exec ssh -F "$dir/ssh_config" loopback "$@"
SH
cat > worker <<'SH'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
case "$1" in
    reserve)
        mkdir -p "server/jobs/$3" "server/workspaces/$2/src"
        if mkdir first 2>/dev/null; then
            while [ ! -e resume ]; do sleep 0.05; done
            exit 1
        fi ;;
    go) printf %s "$4" ;;
    run)
        touch running
        while [ ! -e resume ]; do sleep 0.05; done
        echo completed ;;
    cancel|release|renew) ;;
    *) exit 125 ;;
esac
SH
chmod +x worker bin/tailscale
export HOME="$sandbox/home" PATH="$sandbox/bin:$PATH"
export BOILER_REMOTE=always BLOOD_BOILER_HOST=loopback BLOOD_BOILER_ROOT="$sandbox/server" BLOOD_WORKER="$sandbox/worker"
unset GOROOT GOENV GOFLAGS GOWORK GOEXPERIMENT GOMAXPROCS CC CXX
for project in a b; do
    git init -q "$project"
    echo 'module example.org/probe' > "$project/go.mod"
    echo 'package probe' > "$project/probe.go"
done
cleanup() {
    touch resume
    if [ -f socket ]; then
        ssh -F ssh_config -S "$(cat socket)" -O exit loopback 2>/dev/null || :
    fi
    rm -rf -- "$sandbox"
}
trap cleanup EXIT
await_marker() {
    for _ in $(seq 1 250); do
        if [ -e "$1" ]; then return; fi
        if ! kill -0 "$2" 2>/dev/null; then break; fi
        sleep 0.05
    done
    cat ./*.log >&2
    exit 1
}
(cd a && exec go vet ./...) >a.log 2>&1 &
a=$!
await_marker first "$a"
(cd b && exec go vet ./...) >b.log 2>&1 &
b=$!
await_marker running "$b"
test "$(wc -l < proxies)" -eq 1
kill -TERM "$a"
code=0
wait "$a" || code=$?
test "$code" -eq 143
touch resume
wait "$b" || { cat b.log >&2; exit 1; }
grep -q completed b.log
echo 'SSH cancellation isolation passed'
