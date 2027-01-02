#!/bin/sh
# Exercise real Go with an isolated module, worker and build caches. No downloads.
set -eu
cd "$(dirname "$0")/.."
fixture="$PWD/wrapper/loopback/lambda.py"
mode=${1:-test}
case $mode in test|--benchmark) ;; *) echo "Usage: $0 [--benchmark]" >&2; exit 2 ;; esac
sandbox=$(mktemp -d /tmp/boiler-go.XXXXXXXX)
trap 'rm -rf -- "$sandbox"' EXIT
export BLOOD_REAL="${BLOOD_REAL:-$HOME/.blood/bin/blood}"
export BLOOD_WORKER="$sandbox/worker" BLOOD_BOILER_ROOT="$sandbox/server"
export BOILER_REMOTE=always BLOOD_BOILER_HOST=loopback BOILER_CPUS=2
export GO_REAL="${GO_REAL:-$(command -v go)}"
unset GOFLAGS GOENV GOPATH GOOS GOARCH GOWORK GOPRIVATE GOMAXPROCS GOCACHE GOMODCACHE GOTOOLCHAIN GOROOT CGO_ENABLED
unset GOPROXY GONOPROXY GONOSUMDB GOSUMDB GOAUTH GOINSECURE GOEXPERIMENT GOAMD64 GO111MODULE GODEBUG GOFIPS140
unset GOVCS GOCACHEPROG CC CXX AR PKG_CONFIG CGO_CFLAGS CGO_CPPFLAGS CGO_CXXFLAGS CGO_FFLAGS CGO_LDFLAGS GO_EXTLINK_ENABLED
unset CGO_CFLAGS_ALLOW CGO_CFLAGS_DISALLOW CGO_CPPFLAGS_ALLOW CGO_CPPFLAGS_DISALLOW
unset CGO_CXXFLAGS_ALLOW CGO_CXXFLAGS_DISALLOW CGO_LDFLAGS_ALLOW CGO_LDFLAGS_DISALLOW
unset GCCGO FC PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR CGO_FFLAGS_ALLOW CGO_FFLAGS_DISALLOW
unset GOTMPDIR XDG_CACHE_HOME XDG_CONFIG_HOME BOILER_EXPLAIN BOILER_ARTIFACTS
mkdir -p "$sandbox/bin" "$sandbox/client/cmd/app" "$sandbox/server/go/toolchains"
profile=--dev
if [ "$mode" = --benchmark ]; then profile=--release; fi
(cd worker && "$BLOOD_REAL" build "$profile" worker.main -o "$BLOOD_WORKER")
(cd wrapper && "$BLOOD_REAL" build "$profile" wrapper.main -o "$sandbox/go")
ln -s "$sandbox/go" "$sandbox/bin/go"
(cd wrapper/loopback && "$BLOOD_REAL" build "$profile" loopback.main -o "$sandbox/bin/tailscale")
cd "$sandbox/client"
export HOME="$sandbox/home"
mkdir -p "$HOME"
version=$("$GO_REAL" env GOVERSION)
sdk=$("$GO_REAL" env GOROOT)
tool="$sandbox/server/go/toolchains/$version"
export PATH="$sandbox/bin:$sdk/bin:$PATH"
git init -q
printf 'module example.org/probe\n\ngo 1.22\n' > go.mod
echo 'package probe; const Message = "first"' > probe.go
cat > cmd/app/main.go <<'GO'
package main
import ("fmt"; "example.org/probe")
func main() { fmt.Println(probe.Message) }
GO
cat > probe_test.go <<'GO'
package probe
import "testing"
func TestProbe(t *testing.T) { if Message == "" { t.Fatal("missing message") } }
GO

if [ "$mode" = --benchmark ]; then
    ln -s "$sdk" "$tool"
    cp -R . "$sandbox/second"
    measure() {
        label=$1
        shift
        start=$(date +%s%3N)
        "$@"
        printf '%s %s ms\n' "$label" "$(($(date +%s%3N) - start))"
    }
    concurrent() {
        (cd "$sandbox/second" && "$@") &
        other=$!
        "$@"
        wait "$other"
    }
    # Fresh HOME and worker guarantee independent caches. Match the CPU budgets.
    for side in local loopback; do
        if [ "$side" = local ]; then
            set -- env GOMAXPROCS="$BOILER_CPUS" "$GO_REAL" test -p "$BOILER_CPUS"
        else
            set -- go test
        fi
        measure "$side/cold" "$@" ./...
        measure "$side/warm" "$@" ./...
        measure "$side/concurrent" concurrent "$@" -count=1 ./...
    done
    cache="$sandbox/server/cache"
    measure pack tar --zstd -cf "$sandbox/build.tar.zst" -C "$cache" go-build
    du -h "$sandbox/build.tar.zst"
    rm -rf -- "$cache/go-build"
    measure restore tar --zstd -xf "$sandbox/build.tar.zst" -C "$cache"
    measure restored go test ./...
    exit 0
fi

test "$(go version)" = "$("$GO_REAL" version)"
# Match the symlink installation. Reject a recursive override before testing PATH lookup.
if GO_REAL="$sandbox/bin/go" timeout 5 go version 2>"$sandbox/recursive.log"; then exit 1; fi
grep -q 'GO_REAL points back to this wrapper' "$sandbox/recursive.log"
(unset GO_REAL; test "$(timeout 5 go version)" = "go version $version linux/amd64")
# Exercise first-use installation offline. The download stub verifies the
# version lock and supplies an archive whose digest can be deliberately wrong.
(
    export fixture_dir="$sandbox/sdk-fixture" sdk_version=go1.26.1
    mkdir -p "$fixture_dir/go/bin" "$fixture_dir/empty"
    printf '#!/bin/sh\necho go version "$sdk_version" linux/amd64\n' > "$fixture_dir/go/bin/go"
    chmod +x "$fixture_dir/go/bin/go"
    tar -czf "$fixture_dir/sdk.tar.gz" -C "$fixture_dir" go
    cat > "$fixture_dir/curl" <<'SH'
#!/bin/sh
set -eu
if flock -n "$BLOOD_BOILER_ROOT/go/toolchains/$sdk_version.lock" true; then exit 99; fi
while [ "$1" != -o ]; do shift; done
case "$2" in
    releases.json)
        printf '[{"version":"%s","stable":true,"files":[{"filename":"%s.linux-amd64.tar.gz","kind":"archive","sha256":"%s"}]}]' \
            "$sdk_version" "$sdk_version" "$digest" > "$2" ;;
    "$sdk_version.linux-amd64.tar.gz") cp "$fixture_dir/sdk.tar.gz" "$2" ;;
    *) exit 2 ;;
esac
SH
    chmod +x "$fixture_dir/curl"
    export PATH="$fixture_dir:$PATH"
    "$BLOOD_WORKER" reserve sdk setup go
    target="$BLOOD_BOILER_ROOT/go/toolchains/$sdk_version"
    job="$BLOOD_BOILER_ROOT/jobs/setup"
    if digest="$(printf '%064d' 0)" "$BLOOD_WORKER" go sdk setup "$sdk_version" 0; then exit 1; fi
    test ! -e "$target"
    test ! -e "$job/go"
    export digest="$(sha256sum "$fixture_dir/sdk.tar.gz" | cut -d' ' -f1)"
    test "$("$BLOOD_WORKER" go sdk setup "$sdk_version" 0)" = "$sdk_version"
    test -x "$target/bin/go"
    test -z "$(ls -A "$job/tmp")"
    "$BLOOD_WORKER" release sdk setup
    "$BLOOD_WORKER" reserve sdk cgo go
    if PATH="$fixture_dir/empty" "$BLOOD_WORKER" go sdk cgo "$sdk_version" 1 2>"$sandbox/cc.log"; then exit 1; fi
    test ! -s "$sandbox/cc.log"
    test ! -e "$BLOOD_BOILER_ROOT/jobs/cgo/go"
    "$BLOOD_WORKER" release sdk cgo
    rm -rf "$target" "$BLOOD_BOILER_ROOT/workspaces/sdk"
)

# A toolchain mismatch must stop before sync. Auto can still run the original command.
mkdir -p "$tool/bin"
printf '#!/bin/sh\necho go version go1.0.0 linux/amd64\n' > "$tool/bin/go"
chmod +x "$tool/bin/go"
if go vet ./...; then echo 'toolchain mismatch accepted' >&2; exit 1; fi
BOILER_REMOTE=auto go vet ./...
test -z "$(find "$sandbox/server/workspaces" -name go.mod)"
rm -rf -- "$tool"
ln -s "$sdk" "$tool"

cat > worker_test.go <<'GO'
package probe
import ("os"; "runtime"; "strings"; "testing"; "net"; "path/filepath")
func TestScratch(t *testing.T) {
    listener, err := net.Listen("unix", filepath.Join(t.TempDir(), "test.sock"))
    if err != nil { t.Fatal(err) }
    listener.Close()
    dir, err := os.MkdirTemp("", "modcache")
    if err != nil { t.Fatal(err) }
    if err := os.WriteFile(filepath.Join(dir, "file"), nil, 0444); err != nil { t.Fatal(err) }
    if err := os.Chmod(dir, 0555); err != nil { t.Fatal(err) }
}
func TestWorker(t *testing.T) {
    t.TempDir()
    cwd, err := os.Getwd()
    if err != nil || !strings.Contains(cwd, "/server/workspaces/") { t.Fatal("unexpected cwd", cwd, err) }
    if runtime.GOMAXPROCS(0) != 2 { t.Fatal("CPU budget", runtime.GOMAXPROCS(0)) }
    for key, dir := range map[string]string{"GOCACHE": "go-build", "GOMODCACHE": "go-mod"} {
        if !strings.HasSuffix(os.Getenv(key), "/server/cache/" + dir) { t.Fatal("unexpected cache", key, os.Getenv(key)) }
    }
}
GO
cat > race_test.go <<'GO'
//go:build race

package probe
import "testing"
func TestRaceEnabled(t *testing.T) {}
GO
touch .env
# Model the OpenSSH socket and count actual channels for each sync route.
mkdir "$sandbox/trace"
cat > "$sandbox/trace/tailscale" <<'SH'
#!/bin/sh
set -eu
if [ "$1" = whois ]; then
    test -n "${TEST_PEER:-}" || exit 1
    printf '{"Node":{"StableID":"%s","Key":"fixture"}}\n' "$TEST_PEER"
    exit 0
fi
socket=${3#-oControlPath=}
case "$socket" in
    /*/ssh) touch "$socket" ;;
    /run/user/*/blood-boiler-*)
        if [ "$4" = -oControlMaster=auto ]; then
            test "$7" = -fn && test "$8" = true || exit 125
            printf '%s master\n' "$socket" >> "$TRACE"
            exit 0
        fi
        test "$4" = -oControlMaster=no || exit 125 ;;
    *) exit 125 ;;
esac
case "$6" in
    "bash -c "*) op=reserve; if [ "${7:-}" = --server ]; then op=joined; fi ;;
    "set -C;"*) op=run ;;
    rsync) op=rsync ;;
    *) op=$7 ;;
esac
printf '%s %s\n' "$socket" "$op" >> "$TRACE"
if [ "${DROP_COMMAND:-}" = "$op" ] && [ "${socket#/run/user/}" != "$socket" ]; then exit 255; fi
if [ "${DROP_REPLY:-}" = "$op" ] && [ "${socket#/run/user/}" != "$socket" ]; then
    "$BLOOD_BOILER_ROOT/../bin/tailscale" "$@"
    exit 255
fi
exec "$BLOOD_BOILER_ROOT/../bin/tailscale" "$@"
SH
cat > "$sandbox/trace/ssh" <<'SH'
#!/bin/sh
set -eu
test "$3" = -S && test "$5" = -O && test "$6" = exit || exit 125
printf '%s exit\n' "$4" >> "$TRACE"
SH
chmod +x "$sandbox/trace/"*
export TRACE="$sandbox/transport.log"
go test ./...
empty() { test -d "$1" && test -z "$(ls -A "$1")"; }
# Looking for test artifacts adds one channel. Without any, nothing is saved.
PATH="$sandbox/trace:$PATH" TMPDIR=/tmp go test ./...
test "$(grep -c ' rsync$' "$TRACE")" -eq 1
test "$(wc -l < "$TRACE")" -eq 4
empty "$HOME/.cache/blood-boiler/artifacts"
empty "$sandbox/server/jobs"
rm "$TRACE"
# A passing test with on-failure is released on the channel that ran it.
BOILER_ARTIFACTS=on-failure PATH="$sandbox/trace:$PATH" TMPDIR=/tmp go test ./...
test "$(wc -l < "$TRACE")" -eq 3
empty "$sandbox/server/jobs"
rm "$TRACE"
export BOILER_ARTIFACTS=never
# A fresh reservation must preserve cache hits for tests reading TMPDIR.
PATH="$sandbox/trace:$PATH" TMPDIR=/tmp go test ./... > "$sandbox/repeat.log"
test "$(cut -d' ' -f1 "$TRACE" | sort -u | wc -l)" -eq 1
test "$(grep -c ' rsync$' "$TRACE")" -eq 0
grep -q ' reserve$' "$TRACE"
# One reserve + fingerprint channel, one run + release channel, then exit.
test "$(wc -l < "$TRACE")" -eq 3
test -z "$(ls -A "$sandbox/server/jobs")"
tail -1 "$TRACE" | grep -q ' exit$'
grep -E '^ok[[:space:]]+example.org/probe[[:space:]]+\(cached\)$' "$sandbox/repeat.log"
test -z "$(ls -A "$sandbox/server/tmp")"
# A dropped reserve reply may have created a lease. Reconcile it once on
# a private connection. Never replay a run after losing its reply.
if [ "$(stat -c '%u:%a' "/run/user/$(id -u)" 2>/dev/null || :)" = "$(id -u):700" ]; then
    (
        export TEST_PEER=fixture PATH="$sandbox/trace:$PATH" TMPDIR=/tmp
        : > "$TRACE"
        DROP_REPLY=reserve go test ./...
        test "$(grep -c ' reserve$' "$TRACE")" -eq 2
        grep -q '/ssh cancel$' "$TRACE"
        test "$(grep -c ' rsync$' "$TRACE")" -eq 0
        tail -1 "$TRACE" | grep -q ' exit$'
        : > "$TRACE"
        code=0
        DROP_REPLY=run go test ./... || code=$?
        test "$code" -eq 255
        test "$(grep -c ' run$' "$TRACE")" -eq 1
        grep -q '/ssh cancel$' "$TRACE"
        : > "$TRACE"
        code=0
        DROP_REPLY=run go build -buildvcs=false -o "$sandbox/lost" ./cmd/app || code=$?
        test "$code" -eq 255
        test ! -e "$sandbox/lost"
        grep -q '/ssh cancel$' "$TRACE"
        test "$(grep -c ' run$' "$TRACE")" -eq 1
        test -z "$(ls -A "$sandbox/server/jobs")"
        # A release lost after a download moves to a private connection.
        cat > saved_test.go <<'GO'
package probe
import ("os"; "testing")
func TestSaved(t *testing.T) {
    if err := os.WriteFile(os.Getenv("BOILER_ARTIFACT_DIR")+"/seed", []byte("42"), 0600); err != nil { t.Fatal(err) }
}
GO
        : > "$TRACE"
        DROP_COMMAND=release BOILER_ARTIFACTS=always go test -run TestSaved . 2> "$sandbox/saved.log"
        grep -q ' release$' "$TRACE"
        grep -q '/ssh cancel$' "$TRACE"
        empty "$sandbox/server/jobs"
        saved=$(sed -n 's/.*Artifacts saved to \(.*\) (1 file, 2 B)$/\1/p' "$sandbox/saved.log")
        test "$(cat "$saved/seed")" = 42
        rm -r "$saved" saved_test.go
        go test ./... # Sync the removal for the fingerprint checks below.
    )
fi

# Verify the actual receiver tree, including extra files and permissions.
# A same-size edit with the old timestamp must defeat both shortcuts.
(
    export PATH="$sandbox/trace:$PATH" TMPDIR=/tmp BLOOD_BOILER_TIMING=1
    set -- "$sandbox"/server/workspaces/*
    mirror=$1/src
    echo stale > "$mirror/stale"
    chmod +x "$mirror/probe.go"
    sed -i 's/first/wrong/' "$mirror/probe.go"
    touch -r probe.go "$mirror/probe.go"
    : > "$TRACE"
    go test ./... 2>"$sandbox/repair.log"
    grep -q 'fingerprint mismatch' "$sandbox/repair.log"
    grep -q ' rsync$' "$TRACE"
    test ! -e "$mirror/stale" && test ! -x "$mirror/probe.go"
    cmp probe.go "$mirror/probe.go"
    # A fresh local edit should go directly to the combined channel.
    cp -p probe.go "$sandbox/original"
    sed -i 's/first/other/' probe.go
    touch -r "$sandbox/original" probe.go
    cat > "$sandbox/busy" <<'SH'
#!/bin/sh
if [ "$1" = reserve ] && mkdir "$BLOOD_BOILER_ROOT/busy-once" 2>/dev/null; then exit 75; fi
exec "$(dirname "$0")/worker" "$@"
SH
    chmod +x "$sandbox/busy"
    : > "$TRACE"
    BLOOD_WORKER="$sandbox/busy" go test ./...
    test "$(grep -c ' joined$' "$TRACE")" -eq 2
    test "$(grep -c ' run$' "$TRACE")" -eq 1
    cmp probe.go "$mirror/probe.go"
    cp -p "$sandbox/original" probe.go
    go test ./...
    cmp probe.go "$mirror/probe.go"
)
BOILER_CPUS=3 go test -p 2 -run TestWorker -count=1 ./...
go test -race -count=1 -v ./... > "$sandbox/race.log" || { cat "$sandbox/race.log"; exit 1; }
grep 'PASS: TestRaceEnabled' "$sandbox/race.log"
set -- "$sandbox"/server/workspaces/*
test "$#" -eq 1
mirror=$1/src
test -f "$mirror/worker_test.go"
test ! -e "$mirror/.env"
test -d "$sandbox/server/cache/go-build"
python3 "$fixture" go

# Go reports a logical PWD for a checkout entered through a symlink.
ln -s "$sandbox/client" "$sandbox/alias"
mkdir off
(cd "$sandbox/alias" && GOENV=off go vet ./cmd/app/)
rmdir off
# Never discover an unrelated go.work above the mirror.
echo broken > "$sandbox/server/workspaces/go.work"
go vet ./...
rm "$sandbox/server/workspaces/go.work"
touch vet-input
go vet ./...
test -f "$mirror/vet-input"
rm vet-input
go build ./...
test ! -e "$mirror/vet-input"
go build -buildvcs=false -o "$sandbox/first app" ./cmd/app
test "$("$sandbox/first app")" = first
go build -buildvcs=false -o nested/app ./cmd/app
test "$(nested/app)" = first
go build -buildvcs=false -o nested/app ./cmd/app
test ! -e "$mirror/nested/app"
ln -s missing nested/dangling
ln -s nested redirect
for path in nested/dangling redirect/app; do
    if go build -buildvcs=false -o "$path" ./cmd/app/; then echo 'unsafe output accepted' >&2; exit 1; fi
done
test -L nested/dangling
BOILER_REMOTE=auto go build -buildvcs=false -o redirect/local-app ./cmd/app/ 2>"$sandbox/redirect.log"
grep -q 'Local execution.*unsafe output directory' "$sandbox/redirect.log"
test "$(nested/local-app)" = first
rm -rf nested redirect
if go build -o "$sandbox/stamped" ./cmd/app; then echo 'VCS metadata lost' >&2; exit 1; fi
test ! -e "$sandbox/stamped"
echo 'package probe; const Message = "edited"' > probe.go
(cd cmd/app && go build -buildvcs=false -o "$sandbox/app" .)
test "$("$sandbox/app")" = edited
grep -q edited "$mirror/probe.go"

# Unsupported flags, private settings and external members stay local before sync.
touch local-only
echo 'CC=cc' > local.env
if GOENV=local.env go vet ./...; then echo 'relative override accepted' >&2; exit 1; fi
GOENV=./local.env BOILER_REMOTE=auto go vet ./... 2>"$sandbox/local-env.log"
grep -q 'Local execution.*client-specific Go setting CC' "$sandbox/local-env.log"
rm local.env
go test -coverprofile=coverage.out -run TestProbe .
test -s coverage.out
rm coverage.out
GOPRIVATE=example.org BOILER_REMOTE=auto go vet ./...
PKG_CONFIG_PATH=/client/lib BOILER_REMOTE=auto go vet ./...
printf 'go 1.22\nuse (\n .\n ../other\n)\n' > go.work
mkdir ../other
printf 'module example.org/other\n\ngo 1.22\n' > ../other/go.mod
BOILER_REMOTE=auto go vet ./...
rm go.work
"$GO_REAL" mod edit -replace=example.org/other=../other
BOILER_REMOTE=auto go vet ./...
"$GO_REAL" mod edit -dropreplace=example.org/other
test ! -e "$mirror/local-only"
rm local-only
# Discover go.work from a member and keep the working directory relative to it.
mkdir member
printf 'module example.org/member\n\ngo 1.22\n' > member/go.mod
printf 'go 1.22\nuse (\n .\n ./member\n)\n' > go.work
cat > member/member_test.go <<'GO'
package member
import ("example.org/probe"; "testing")
func TestWorkspace(t *testing.T) {
    if probe.Message != "edited" { t.Fatal("unexpected sibling module") }
}
GO
(cd member && go test -count=1 ./...)
test -f "$mirror/go.work"
test -f "$mirror/member/member_test.go"
rm -rf member go.work

# A vendored checkout must not silently switch to the public module proxy.
mkdir vendor
touch vendor/modules.txt
echo vendor/ > .gitignore
if go vet ./...; then echo 'ignored vendor tree was accepted' >&2; exit 1; fi
git add -f vendor/modules.txt
go vet ./...
test -f "$mirror/vendor/modules.txt"
git rm -q -f vendor/modules.txt
rm -rf vendor .gitignore

# A lost reply after submission must not turn into a successful local vet.
cat > "$sandbox/exit75" <<'SH'
#!/bin/sh
if [ "$1" = run ]; then exit 75; fi
exec "$(dirname "$0")/worker" "$@"
SH
chmod +x "$sandbox/exit75"
code=0
BOILER_REMOTE=auto BLOOD_WORKER="$sandbox/exit75" go vet ./... || code=$?
test "$code" -eq 75

# Two clients can use the same worker caches from different workspaces.
cp -R . "$sandbox/second"
(cd "$sandbox/second" && go test -count=1 ./...) &
other=$!
go test -count=1 ./...
wait "$other"
test "$(find "$sandbox/server/workspaces" -name worker_test.go | wc -l)" -eq 2

# Tests can save files whether they pass or fail. The client keeps the test's
# exit code and output, skips links and releases the job in every case.
unset BOILER_ARTIFACTS
cat > artifact_test.go <<'GO'
package probe
import ("os"; "path/filepath"; "testing")
func TestArtifact(t *testing.T) {
    dir := os.Getenv("BOILER_ARTIFACT_DIR")
    if err := os.MkdirAll(filepath.Join(dir, "seeds"), 0500|0200); err != nil { t.Fatal(err) }
    if err := os.WriteFile(filepath.Join(dir, "seeds", "a b.txt"), []byte("seed=42\n"), 0400); err != nil { t.Fatal(err) }
    if err := os.Symlink("/etc/passwd", filepath.Join(dir, "link")); err != nil { t.Fatal(err) }
    if _, err := os.Stat("fail"); err == nil { t.Fatal("expected failure") }
}
func TestRemoved(t *testing.T) {
    if err := os.RemoveAll(os.Getenv("BOILER_ARTIFACT_DIR")); err != nil { t.Fatal(err) }
}
func unreadable(t *testing.T) {
    if err := os.WriteFile(filepath.Join(os.Getenv("BOILER_ARTIFACT_DIR"), "unreadable"), []byte("x"), 0); err != nil { t.Fatal(err) }
}
func TestUnreadable(t *testing.T) { unreadable(t) }
func TestPartial(t *testing.T) { TestArtifact(t); unreadable(t) }
GO
saved="$HOME/.cache/blood-boiler/artifacts"
artifact() {
    rm -rf -- "$saved"
    code=0
    go test -count=1 -run "^${1:-TestArtifact}\$" . > "$sandbox/artifact.out" 2> "$sandbox/artifact.log" || code=$?
    empty "$sandbox/server/jobs"
    test -z "$(find "$sandbox/server/workspaces" -name lease)"
    if grep -q 'link' "$sandbox/artifact.out"; then exit 1; fi
}
downloaded() {
    set -- "$saved"/*
    test "$#" -eq 1 && test "$(ls -A "$saved" | wc -l)" -eq 1
    test "$(cat "$1/seeds/a b.txt")" = 'seed=42'
    test -w "$1/seeds/a b.txt" && test ! -e "$1/link" && test ! -L "$1/link"
    grep -Fq "${label:-Artifacts} saved to $1 (1 file, 8 B)" "$sandbox/artifact.log"
}
artifact
test "$code" -eq 0
downloaded
BOILER_ARTIFACTS=always artifact
downloaded
artifact TestRemoved
test "$code" -eq 0
empty "$saved"
if grep -iq 'artifacts' "$sandbox/artifact.log"; then exit 1; fi
# Keep files that arrived before a failure, but never an empty directory.
artifact TestPartial
test "$code" -eq 0
label='Incomplete artifacts'
downloaded
label=
grep -q 'Could not download artifacts · rsync failed (23), some files are missing' "$sandbox/artifact.log"
artifact TestUnreadable
test "$code" -eq 0
empty "$saved"
if grep -q 'saved to' "$sandbox/artifact.log"; then exit 1; fi
grep -q 'Could not download artifacts · rsync failed (23)$' "$sandbox/artifact.log"
BOILER_ARTIFACTS=on-failure artifact
test "$code" -eq 0
test ! -e "$saved"
touch fail
BOILER_ARTIFACTS=on-failure artifact
test "$code" -eq 1
downloaded
BOILER_ARTIFACTS=never artifact
test "$code" -eq 1
test ! -e "$saved"
# A broken download must not hide the test result.
mkdir "$sandbox/broken"
cat > "$sandbox/broken/rsync" <<'SH'
#!/bin/sh
case "$*" in *--ignore-missing-args*) exit 12 ;; esac
exec "$REAL_RSYNC" "$@"
SH
chmod +x "$sandbox/broken/rsync"
export REAL_RSYNC="$(command -v rsync)"
PATH="$sandbox/broken:$PATH" artifact
test "$code" -eq 1
empty "$saved"
grep -q 'Could not download artifacts · rsync failed (12)' "$sandbox/artifact.log"
# Stopping a download stops the command and leaves no partial files.
sed -i 's/exit 12/touch "$SLOW"; exec sleep 60/' "$sandbox/broken/rsync"
export SLOW="$sandbox/slow"
PATH="$sandbox/broken:$PATH" go test -count=1 -run TestArtifact . &
client=$!
for _ in $(seq 1 300); do
    if [ -f "$SLOW" ]; then break; fi
    kill -0 "$client"
    sleep 0.1
done
test -f "$SLOW"
kill -TERM "$client"
code=0
wait "$client" || code=$?
test "$code" -eq 143
empty "$saved"
empty "$sandbox/server/jobs"
rm artifact_test.go fail
export BOILER_ARTIFACTS=never

# Interrupt a running test and check that both the lease and job are reclaimed.
cat > cancel_test.go <<'GO'
package probe
import ("os"; "testing"; "time")
func TestCancel(t *testing.T) {
    if err := os.WriteFile("started", nil, 0600); err != nil { t.Fatal(err) }
    time.Sleep(60 * time.Second)
}
GO
: > "$TRACE"
PATH="$sandbox/trace:$PATH" TMPDIR=/tmp go test -run TestCancel -count=1 ./... &
client=$!
for _ in $(seq 1 300); do
    if [ -f "$mirror/started" ]; then break; fi
    kill -0 "$client"
    sleep 0.1
done
kill -TERM "$client"
code=0
wait "$client" || code=$?
test -f "$mirror/started"
test "$code" -eq 143
grep -q ' cancel$' "$TRACE"
tail -1 "$TRACE" | grep -q ' exit$'
test -z "$(find "$sandbox/server/workspaces" -name lease)"
test -z "$(ls -A "$sandbox/server/tmp")"
test -z "$(ls -A "$sandbox/server/jobs")"
