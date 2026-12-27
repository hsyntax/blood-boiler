#!/bin/sh
# Exercise both S3 paths against an isolated local Moto server. The fixture
# downloads public crates. It never needs credentials or a deployed worker.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
stage=$(mktemp -d /tmp/boiler-bench.XXXXXXXX)
server=
daemon=
stop_worker() {
    if [ -n "$daemon" ]; then
        kill "$daemon" 2>/dev/null || true
        wait "$daemon" 2>/dev/null || true
        daemon=
    fi
}
cleanup() {
    stop_worker
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
export CARGO_REAL="${CARGO_REAL:-$HOME/.cargo/bin/cargo}"
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
export BLOOD_BOILER_ROOT="$stage/server" BLOOD_BOILER_HOST=loopback BOILER_REMOTE=always BOILER_CACHE_STATS=1
export BLOOD_WORKER="$repo/dist/worker" BLOOD_CACHE_BUCKET=boiler-benchmark
export BLOOD_CACHE_SCOPE=$(printf benchmark | sha256sum | cut -d' ' -f1)
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_REGION=us-east-1 AWS_EC2_METADATA_DISABLED=true
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
unset AWS_PROFILE AWS_SESSION_TOKEN AWS_IGNORE_CONFIGURED_ENDPOINT_URLS
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export AWS_ENDPOINT_URL="http://127.0.0.1:$port" SCCACHE_S3_USE_SSL=false
export AWS_ENDPOINT_URL_S3=$AWS_ENDPOINT_URL SCCACHE_ENDPOINT=$AWS_ENDPOINT_URL
moto_server -H 127.0.0.1 -p "$port" >"$stage/moto.log" 2>&1 &
server=$!
curl -fs --retry 8 --retry-connrefused --retry-delay 1 "$AWS_ENDPOINT_URL/" >/dev/null
curl -fsS -X PUT "$AWS_ENDPOINT_URL/$BLOOD_CACHE_BUCKET" >/dev/null
mkdir -p "$stage/bin" "$stage/client/src"
(cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$stage/bin/tailscale")
export PATH="$stage/bin:$repo/dist:$PATH"
sc=$(command -v sccache)
prepare_worker() {
    root=$BLOOD_BOILER_ROOT
    mkdir -p "$root/cargo/bin"
    for proxy in rustup cargo rustc rustdoc; do
        ln -s "$(dirname "$CARGO_REAL")/$proxy" "$root/cargo/bin/$proxy"
    done
    ln -s "$root/cache/registry" "$root/cargo/registry"
    ln -s "$repo/worker/sccache.sh" "$root/cargo/bin/boiler-sccache"
    ln -s "$sc" "$root/cargo/bin/sccache"
    ln -s "$root/sccache.sock" "$root/cargo/bin/sccache.sock"
    echo "$BLOOD_CACHE_BUCKET $AWS_REGION $BLOOD_CACHE_SCOPE" > "$root/sccache.conf"
    (cd "$root" && exec ./cargo/bin/boiler-sccache serve) &
    daemon=$!
    for _ in $(seq 1 100); do
        kill -0 "$daemon"
        if [ -S "$root/sccache.sock" ]; then return; fi
        sleep 0.1
    done
    echo "Timed out starting sccache" >&2
    exit 1
}
measure() {
    start=$(date +%s%3N)
    cargo build --release --locked 2>"$stage/$1.log" || { cat "$stage/$1.log"; exit 1; }
    printf '%s %s ms\n' "$1" "$(($(date +%s%3N) - start))"
    grep -E '^Cache (hits |misses |location )' "$stage/$1.log" || { cat "$stage/$1.log"; exit 1; }
    ./target/release/probe
}
prepare_worker
mkdir -p "$root/cache/registry"
cd "$stage/client"
git init -q
printf '[package]\nname="probe"\nversion="0.1.0"\nedition="2021"\n[dependencies]\nregex="=1.11.1"\n' > Cargo.toml
echo 'fn main(){ assert!(regex::Regex::new("ok").unwrap().is_match("ok")); }' > src/main.rs
"$CARGO_REAL" generate-lockfile
measure cold
measure incremental
# Force Cargo to request the same crates again, without relying on target/.
rm -rf -- "$root"/workspaces/*/target
reads() { grep -c "GET /$BLOOD_CACHE_BUCKET/cache/sccache/" "$stage/moto.log" || true; }
before=$(reads)
test "$before" -gt 0
measure local
grep -Eq '^Cache hits \(Rust\) +[1-9]' "$stage/local.log"
test "$(reads)" -eq "$before"
"$repo/dist/cache" save
stop_worker
rm -rf -- "$stage/server"
prepare_worker
"$repo/dist/cache" restore
test -n "$(find "$root/cache/registry/cache" -name 'regex-*.crate' -print -quit)"
test ! -e "$root/cache/registry/src"
measure restored
grep -Eq '^Cache hits \(Rust\) +[1-9]' "$stage/restored.log"
