#!/usr/bin/env bash
# Exercise an already deployed staging gateway with two dedicated owner keys.
set -euo pipefail
if [[ $# != 4 || $1 != --provision ]]; then
    echo "Usage: $0 --provision staging-host owner-key-a owner-key-b" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
export BOILER_GATEWAY=$2 BOILER_REMOTE=always
[[ $BOILER_GATEWAY =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ && -x $root/dist/blood ]]
keys=("$(realpath "$3")" "$(realpath "$4")")
for key in "${keys[@]}"; do [[ -f $key ]]; done

gateway_command() {
    local key=$1
    shift
    ssh -T -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o BatchMode=yes \
        -o ControlPath=none -o ClearAllForwardings=yes -o ForwardAgent=no \
        -o ConnectTimeout=15 -i "$key" "boiler@$BOILER_GATEWAY" "$@" --json </dev/null
}

# Avoid stopping an existing worker during cleanup. Use idle, dedicated accounts.
owners=()
for key in "${keys[@]}"; do
    owners+=("$(gateway_command "$key" whoami | jq -er 'select(.state=="ok" and .role=="owner") | .account')")
    gateway_command "$key" status | jq -e '.state=="terminated"' >/dev/null
done
[[ -n ${owners[0]} && -n ${owners[1]} && ${owners[0]} != "${owners[1]}" ]]
dir=$(mktemp -d)
started=()
cleanup() {
    local rc=$?
    trap - EXIT
    for key in "${started[@]}"; do
        if ! gateway_command "$key" stop | jq -e '.state=="draining" or .state=="terminated"' >/dev/null; then
            echo "A staging worker may still be running. Check staging status." >&2
            rc=1
        fi
    done
    rm -rf -- "$dir"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
cd "$dir"
git init -q
echo 'Package { name: "probe" }' >package.blood
echo 'namespace probe; pub fn main() -> u8 { 0 }' >main.blood
git add package.blood main.blood
workers=()
for key in "${keys[@]}"; do
    started+=("$key")
    BOILER_IDENTITY=$key "$root/dist/blood" build --dev probe.main -o "$dir/result"
    "$dir/result"
    rm "$dir/result"
    workers+=("$(gateway_command "$key" status | jq -er 'select(.state=="ready") | .instance | select(test("^i-[a-f0-9]{17}$"))')")
    gateway_command "$key" usage | jq -e '.state=="ok" and (.worker_seconds | type=="number")' >/dev/null
done
[[ ${workers[0]} != "${workers[1]}" ]]
echo "Two accounts built on distinct staging workers. Requesting shutdown."
