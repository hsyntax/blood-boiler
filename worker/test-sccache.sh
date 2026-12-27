#!/usr/bin/env bash
# Exercise job isolation with the pinned sccache, rustc and a user systemd manager.
set -euo pipefail
cd "$(dirname "$0")"
launcher=$PWD/sccache.sh
compiler=$(rustup which rustc)
root=$(mktemp -d /tmp/boiler-sccache.XXXXXXXX)
unit="boiler-sccache-${root##*.}.scope"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
daemon=
cleanup() {
    systemctl --user stop "$unit" 2>/dev/null || true
    if [[ -n $daemon ]]; then kill "$daemon" 2>/dev/null || true; fi
    wait || true
    rm -rf -- "$root"
}
trap cleanup EXIT
cd "$root"
unset RUSTC_WRAPPER SCCACHE_LOG SCCACHE_BUCKET SCCACHE_MULTILEVEL_CHAIN SCCACHE_MAX_FRAME_LENGTH
export CARGO_HOME="$root/cargo" SCCACHE_CONF=/dev/null
mkdir -p cargo/bin
ln -s "$(command -v sccache)" cargo/bin/sccache
ln -s "$root/sccache.sock" cargo/bin/sccache.sock
# Use only disk here. The Cargo benchmark exercises the complete S3 chain.
"$launcher" serve &
daemon=$!
export SCCACHE_DIR="$root/fallback"
for _ in {1..100}; do
    [[ -S sccache.sock ]] && break
    kill -0 "$daemon"
    sleep 0.1
done
[[ -S sccache.sock ]]

# Hold rustc open on input so its cgroup can be checked without a timing race.
mkfifo blocked.rs
# The compressed cache entry must exceed sccache's default 8 MiB IPC limit.
head -c 12582912 /dev/urandom > blob
echo 'pub static BLOB: &[u8] = include_bytes!("blob");' > probe.rs
compile=(sh -c 'exec "$RUSTC_WRAPPER" "$@"' sh "$compiler" --crate-name probe --crate-type lib --emit dep-info,link --out-dir .)
export SCCACHE_LOG=info CARGO_INCREMENTAL=1
systemd-run --user --scope --expand-environment=no --unit="$unit" -p CPUQuota=100% -p MemoryMax=512M \
    "$launcher" "${compile[@]}" blocked.rs &
job=$!
for _ in {1..100}; do
    group=$(systemctl --user show -p ControlGroup --value "$unit")
    if [[ -n $group ]] && pid=$(pgrep --cgroup "$group" -n -x rustc) &&
        grep -Fq blocked.rs "/proc/$pid/cmdline" 2>/dev/null; then break; fi
    pid=
    kill -0 "$job"
    sleep 0.1
done
[[ -n ${pid:-} ]] || { echo "rustc never appeared in $unit" >&2; exit 1; }
grep -Fq "/$unit" "/proc/$pid/cgroup"
"$launcher" "${compile[@]}" probe.rs
[[ $(stat -c %s libprobe.rlib) -gt 8388608 ]]
kill -0 "$pid"
systemctl --user stop "$unit"
wait "$job" || true
if kill -0 "$pid" 2>/dev/null; then exit 1; fi
kill -0 "$daemon"
rm libprobe.rlib
BOILER_CACHE_STATS=1 "$launcher" "${compile[@]}" probe.rs 2>stats
test -s libprobe.rlib
grep -E '^Cache hits \(Rust\) +[1-9]' stats || { cat stats; exit 1; }

status=0
BOILER_CACHE_STATS=1 "$launcher" sh -c 'exit 75' 2>stats || status=$?
test "$status" = 75

# A stale socket must not let an in-flight job take over the service.
kill -KILL "$daemon"
wait "$daemon" 2>/dev/null || true
daemon=
rm libprobe.rlib
"$launcher" "${compile[@]}" probe.rs
test -s libprobe.rlib
test -L cargo/bin/sccache.sock
rm -f sccache.sock
"$launcher" sh -c 'test -z "${RUSTC_WRAPPER:-}"'
