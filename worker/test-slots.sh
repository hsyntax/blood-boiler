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
echo 4 > "$root/use-systemd"
cat > "$BLOOD_REAL" <<'EOF'
#!/bin/sh
touch "$TMPDIR/ready"
exec sleep 90
EOF
chmod +x "$BLOOD_REAL"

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
    echo '{"args":["check"],"cwd":"."}' > "$job/request.json"
    # Capture the worker PID directly. Killing a shell function would leave
    # the actual launcher and its lock alive, hiding the regression.
    "$worker" run "ws-$n" "$prefix-$n" &
    pid=$!
    if [[ $n == 1 ]]; then first=$pid; fi
    if [[ $n == 5 ]]; then
        wait_for_file "$job/started"
    else
        wait_for_file "$job/tmp/ready"
        active "$n"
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
        echo "Launcher death freed slot $slot while its scope was active" >&2
        exit 1
    fi
done
# Give the queued job multiple scheduler passes, then release the orphan.
sleep 1
active 1
if active 5 || [[ -e "$job/tmp/ready" ]]; then
    echo 'A fifth build started before cancellation' >&2
    exit 1
fi
"$worker" cancel ws-1 "$prefix-1"
wait_for_file "$job/tmp/ready"
if active 1; then exit 1; fi
for n in 2 3 4 5; do active "$n"; done
echo 'Slot retained after launcher death and reclaimed after scope cancellation.'
