#!/usr/bin/env bash
# Exercise the real worker and systemd user manager without SSH or AWS.
set -euo pipefail
cd "$(dirname "$0")/.."
worker=${BLOOD_WORKER:-$PWD/dist/worker}
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
systemctl --user show-environment >/dev/null

# Only install a temporary unit if the user has no configured slice or jobs.
unit="$XDG_RUNTIME_DIR/systemd/user/boiler.slice"
if [[ -n $(systemctl --user show boiler.slice --value -p FragmentPath -p DropInPaths | tr -d '\n') ]] ||
    [[ -n $(systemctl --user show boiler.slice --value -p ControlGroup) &&
       $(systemctl --user show boiler.slice --value -p TasksCurrent) != 0 ]]; then
    echo 'This test needs a user manager without an existing boiler.slice configuration or jobs.' >&2
    exit 1
fi
mkdir -p "$(dirname "$unit")"
was_active=$(systemctl --user show boiler.slice --value -p ActiveState)
installed=false

root=$(mktemp -d /tmp/boiler-slots.XXXXXXXX)
export BLOOD_BOILER_ROOT="$root" BLOOD_REAL="$root/compiler"
prefix="slots-${root##*.}"
active() { systemctl --user is-active --quiet "blood-job-$prefix-$1.scope"; }
cleanup() {
    for n in 1 2 3 4 5; do
        "$worker" cancel "ws-$n" "$prefix-$n" >/dev/null 2>&1 || true
    done
    wait || true
    if $installed; then
        if [[ $was_active != active ]]; then systemctl --user stop boiler.slice || true; fi
        rm -f -- "$unit"
        systemctl --user daemon-reload
    fi
    rm -rf -- "$root"
}
trap cleanup EXIT
# Use a non-integer GiB limit to catch rounding or a hardcoded host size.
export BLOOD_BOILER_PROC="$root/proc"
mkdir -p "$BLOOD_BOILER_PROC"
for n in {0..15}; do echo "cpu$n 0 0 0 0"; done > "$BLOOD_BOILER_PROC/stat"
echo "MemTotal: $(( (7488 * 4 + 1536) * 1024 )) kB" > "$BLOOD_BOILER_PROC/meminfo"
echo '4 15 7488' > "$root/use-systemd"

# A marker and an implicitly created slice alone cannot enforce the budget.
"$worker" reserve probe "$prefix-probe" cargo
echo '{"args":["check"],"cwd":"."}' > "$root/jobs/$prefix-probe/request.json"
if BLOOD_REAL=/bin/true "$worker" run probe "$prefix-probe" 2>"$root/problem"; then
    echo 'Worker accepted an unlimited parent slice' >&2
    exit 1
fi
grep -q 'unexpected boiler.slice CPU quota' "$root/problem" || { cat "$root/problem"; exit 1; }
"$worker" release probe "$prefix-probe"
(set -o noclobber; printf '[Slice]\nCPUQuota=1500%%\n' > "$unit")
installed=true
systemctl --user daemon-reload
systemctl --user start boiler.slice
[[ $(systemctl --user show boiler.slice -p CPUQuotaPerSecUSec --value) == 15s ]]
group=$(systemctl --user show boiler.slice -p ControlGroup --value)
[[ -n $group ]]
read -r quota period < "/sys/fs/cgroup$group/cpu.max"
[[ $quota != max && $quota -eq $((15 * period)) ]]

cat > "$BLOOD_REAL" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = run ]; then
    test "$CARGO_BUILD_JOBS" = 3
else
    if [ -f "$TMPDIR/reduced" ]; then test "$BLOOD_JOBS" = 2; else test "$BLOOD_JOBS" = 7; fi
    test "$BLOOD_JOBSERVER_SLOTS" = 15
fi
if [ -f "$TMPDIR/crash" ]; then
    # The child survives without inheriting any of the compiler's locks.
    python3 -c 'import subprocess; subprocess.Popen(["sleep", "90"], close_fds=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)'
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
    cpus=7
    if [[ $n == 2 ]]; then
        cpus=3
        echo '{"toolchain":"cargo","cpus":3,"cargo_env":["CARGO_BUILD_JOBS=6"],"args":["check"],"cwd":"."}' > "$job/request.json"
        printf %s 1.95.0 > "$job/rust"
        touch "$job/tmp/crash"
    elif [[ $n == 3 ]]; then
        cpus=4
        echo '{"cpus":4,"blood_jobs":2,"args":["check"],"cwd":"."}' > "$job/request.json"
        touch "$job/tmp/reduced"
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
        # The surviving scope alone must keep this slot unavailable.
        flock -n "$root/slot-1" true
    fi
    if [[ $n == 5 ]]; then
        wait_for_file "$job/started"
    else
        wait_for_file "$job/tmp/ready"
        active "$n"
        scope="blood-job-$prefix-$n.scope"
        [[ $(systemctl --user show "$scope" -p Slice --value) == boiler.slice ]]
        [[ $(systemctl --user show "$scope" -p CPUQuotaPerSecUSec --value) == "${cpus}s" ]]
        [[ $(systemctl --user show "$scope" -p MemoryMax --value) == $((7488 * 1024 * 1024)) ]]
    fi
done
[[ ! -e "$job/tmp/ready" ]]
kill -KILL "$first"
status=0
wait "$first" 2>/dev/null || status=$?
[[ $status == 137 ]]
active 1
for slot in 0 2 3; do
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
