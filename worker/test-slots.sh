#!/usr/bin/env bash
# Exercise the real worker and systemd user manager without SSH or AWS.
set -euo pipefail
cd "$(dirname "$0")/.."
worker=${BLOOD_WORKER:-$PWD/dist/worker}
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
systemctl --user show-environment >/dev/null

root=$(mktemp -d /tmp/boiler-slots.XXXXXXXX)
export BLOOD_BOILER_ROOT="$root" BLOOD_REAL="$root/compiler"
prefix="slots-${root##*.}"
active() { systemctl --user is-active --quiet "blood-job-$prefix-$1.scope"; }
cleanup() {
    for n in 1 2 3 4 5; do
        "$worker" cancel "ws-$n" "$prefix-$n" >/dev/null 2>&1 || true
    done
    wait || true
    rm -rf -- "$root"
}
trap cleanup EXIT
# Use a non-integer GiB limit to catch rounding or a hardcoded host size.
echo '4 15 7488' > "$root/use-systemd"
cat > "$BLOOD_REAL" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = run ]; then
    test "$CARGO_BUILD_JOBS" = 7
else
    test "$BLOOD_JOBS" = 7
    test "$BLOOD_JOBSERVER_SLOTS" = 15
fi
if [ -f "$TMPDIR/crash" ]; then
    # A compiler dies while its child still holds the inherited slot lock.
    sleep 90 &
    touch "$TMPDIR/ready"
    kill -KILL "$$"
fi
touch "$TMPDIR/ready"
exec sleep 90
EOF
chmod +x "$BLOOD_REAL"
mkdir -p "$root/cargo/bin"
ln -s "$BLOOD_REAL" "$root/cargo/bin/rustup"

wait_for_file() {
    for ((attempt=0; attempt<200; attempt++)); do
        if [[ -f "$1" ]]; then return; fi
        sleep 0.05
    done
    echo "Timed out waiting for $1" >&2
    return 1
}

for n in 1 2 3 4 5; do
    job="$root/jobs/$prefix-$n"
    "$worker" reserve "ws-$n" "$prefix-$n" >/dev/null
    if [[ $n == 2 ]]; then
        echo '{"toolchain":"cargo","args":["check"],"cwd":"."}' > "$job/request.json"
        printf %s 1.95.0 > "$job/rust"
        touch "$job/tmp/crash"
    else
        echo '{"args":["check"],"cwd":"."}' > "$job/request.json"
    fi
    # Capture the worker PID directly. Killing a shell function would leave
    # the actual launcher and its lock alive, hiding the regression.
    "$worker" run "ws-$n" "$prefix-$n" &
    pid=$!
    if [[ $n == 1 ]]; then first=$pid; fi
    if [[ $n == 2 ]]; then
        status=0
        wait "$pid" || status=$?
        [[ $status == 137 ]]
    fi
    if [[ $n == 5 ]]; then
        wait_for_file "$job/started"
    else
        wait_for_file "$job/tmp/ready"
        active "$n"
        scope="blood-job-$prefix-$n.scope"
        [[ $(systemctl --user show "$scope" -p Slice --value) == boiler.slice ]]
        [[ $(systemctl --user show "$scope" -p CPUQuotaPerSecUSec --value) == 7s ]]
        [[ $(systemctl --user show "$scope" -p MemoryMax --value) == $((7488 * 1024 * 1024)) ]]
    fi
done
[[ ! -e "$job/tmp/ready" ]]
kill -KILL "$first"
status=0
wait "$first" 2>/dev/null || status=$?
[[ $status == 137 ]]
active 1
for slot in 0 1 2 3; do
    if flock -n "$root/slot-$slot" true; then
        echo "Slot $slot was freed while its scope was active" >&2
        exit 1
    fi
done
# Give the queued job multiple scheduler passes, then release the orphan.
sleep 1
active 1
active 2
if active 5 || [[ -e "$job/tmp/ready" ]]; then
    echo 'A fifth build started before cancellation' >&2
    exit 1
fi
"$worker" cancel ws-1 "$prefix-1"
wait_for_file "$job/tmp/ready"
if active 1; then exit 1; fi
for n in 2 3 4 5; do active "$n"; done
"$worker" release ws-2 "$prefix-2"
if active 2; then exit 1; fi
echo 'Slots survived launcher and compiler death and were reclaimed on cancellation and release.'
