# Test the Blood client

Use the [local build tools](../packaging/README.md#requirements) and run these checks from the repository root.
The fixtures override the worker executable with `BLOOD_WORKER` and the storage root with `BLOOD_BOILER_ROOT`.

## Cargo loopback test

Run `./wrapper/test-cargo.sh` from the repository root on Linux x86-64 with a stable, numbered Rust toolchain and Clippy installed via rustup. The script needs `flock` and a readable `/proc/locks`. It builds both ends and tests a temporary dependency-free workspace using the local rustup proxies. It covers workspace and package selection, features, filtered tests, Clippy, remote clean, custom profiles, multiple executables, local program arguments, and incremental rebuilds with old timestamps. It also checks the rustup lock during a failed installation, blocks a build behind a checkpoint lock, and verifies that a remote exit code of 75 reaches the caller. No AWS credentials or deployed worker are required.

## Rust cache benchmark

After [packaging](../packaging/README.md#build-and-deploy), run `./wrapper/benchmark-cargo.sh` on Linux with the build tools, rustup, Python 3, curl, AWS CLI v2, `moto_server` (from `moto[server]`) and sccache 0.23.0 on PATH. The script starts a temporary loopback S3 emulator, uses dummy credentials, and downloads a public regex dependency from crates.io. It creates no cloud resources.

The script times a cold release build, a no-change build on the same worker and a build after deleting the worker and restoring its snapshot. It checks for restored crate archives, executes the binary and requires a Rust compiler cache hit after restoration. The times include client sync and artifact transfer. The cache helper reports save and restore times separately. These measurements exclude EC2 startup and real S3 network latency.

## Offline integration test

Start in the repository root. The loopback fixture acts as both the AWS CLI and
the Tailscale SSH transport for this test only. It runs the real worker, rsync
and Blood compiler locally. No credentials or cloud resources are required.

```sh
(
  set -eu
  export BLOOD_REAL="$HOME/.blood/bin/blood"
  sandbox="$(mktemp -d /tmp/blood-boiler.XXXXXXXX)"
  trap 'rm -rf "$sandbox"' EXIT
  mkdir "$sandbox/bin" "$sandbox/server"
  git init -q "$sandbox/client"
  (cd worker && "$BLOOD_REAL" build --dev worker.main -o "$sandbox/worker")
  (cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/wrapper")
  (cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/tailscale")
  ln -s tailscale "$sandbox/bin/aws"
  export PATH="$sandbox/bin:$PATH" BLOOD_WORKER="$sandbox/worker"
  export BLOOD_BOILER_ROOT="$sandbox/server" BLOOD_CONTROLLER=local-test BLOOD_REMOTE=always
  unset BLOOD_BOILER_HOST BLOOD_DB
  cd "$sandbox/client"
  echo 'Package { name: "probe" }' > package.blood
  echo 'namespace probe; pub fn main() -> u8 { 0 }' > main.blood
  touch .env untracked later-ignored
  wrapper build --dev probe.main -o "$sandbox/result file"
  "$sandbox/result file"
  wrapper run probe.main -- "two words"
  set -- "$sandbox"/server/workspaces/*/src
  test -f "$1/untracked"
  test -f "$1/later-ignored"
  test ! -e "$1"/.env
  rm untracked
  echo later-ignored > .gitignore
  wrapper check
  test ! -e "$1"/untracked
  test ! -e "$1"/later-ignored
  test -z "$(ls -A "$sandbox/server/jobs")"
)
```

To exercise self-hosting with a real source checkout, set `BLOOD_SOURCE` to
the absolute path of a local Blood Git repository. Run the following inside
the subshell above before cleanup. It checks the committed revision and uses
the loopback worker, so allow time for a full local compiler build.

```sh
mkdir "$sandbox/archive"
git -C "$BLOOD_SOURCE" archive HEAD | tar -x -C "$sandbox/archive"
cd "$sandbox/archive"
git init -q
git add -f -- .
BLOOD_STD_STORE=0 wrapper build --dev blood.drive.main -o "$sandbox/compiler"
"$sandbox/compiler" --version
set -- "$sandbox"/server/workspaces/*/seed
test "$#" = 1
cmp "$BLOOD_REAL" "$1"
```

## Linux concurrency and cancellation check

Run this from the repository root after packaging, on a test host with a
working systemd user manager. It starts four short-lived sleep processes in
separate scopes, queues a fifth and checks that cancellation frees a slot.
It uses a temporary root and does not make AWS or Tailscale calls.

```sh
(
  set -eu
  export BLOOD_REAL=/bin/sleep BLOOD_WORKER="$PWD/dist/worker"
  tmp=$(mktemp -d)
  export BLOOD_BOILER_ROOT="$tmp"
  prefix="verify-$$"
  echo 4 >"$tmp/use-systemd"
  job() { "$BLOOD_WORKER" "$1" "work-$2" "$prefix-$2"; }
  active() { systemctl --user is-active --quiet "blood-job-$prefix-$1.scope"; }
  cleanup() {
    for n in 1 2 3 4 5; do job cancel "$n" || true; done
    wait
    rm -rf -- "$tmp"
  }
  trap cleanup EXIT
  for n in 1 2 3 4 5; do
    job reserve "$n" >/dev/null
    echo '{"args":["60"],"cwd":"."}' >"$tmp/jobs/$prefix-$n/request.json"
    job run "$n" &
    if [ "$n" != 5 ]; then
      for t in $(seq 1 50); do active "$n" && break; sleep 0.1; done
      active "$n"
    fi
  done
  sleep 1
  for n in 1 2 3 4; do active "$n"; done
  if active 5; then exit 1; fi
  test -e "$tmp/jobs/$prefix-5/started"
  job cancel 1
  for t in $(seq 1 50); do active 5 && break; sleep 0.1; done
  active 5
  echo 'Four worktrees active and fifth admitted after cancellation.'
)
```
