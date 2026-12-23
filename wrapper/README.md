# Blood client

## Install or update

Keep the wrapper separate from the original compiler. From the repository root
with a packaged client, run the following on Linux.

```sh
install -Dm755 dist/blood "$HOME/.local/blood-boiler/bin/blood"
```

To build the client from source first, run
`(cd wrapper && "$HOME/.blood/bin/blood" build --release wrapper.main -o ../dist/blood)`
after creating `dist`. For a different Blood installation, substitute its stable
launcher path everywhere below. Never use the wrapper itself as the seed.

## Enable for shells, scripts and agents

Put `$HOME/.local/bin` first on your PATH. The following Linux setup assumes its
`blood` entry is absent or a symlink to your compiler. Keep the real compiler
at `$HOME/.blood/bin/blood` or set `BLOOD_REAL` to its absolute path. Adjust the
controller and region to match your deployment. Enabling this for your user
allows supported commands in any trusted project to upload source and incur
AWS charges.

```sh
mkdir -p "$HOME/.local/bin" "$HOME/.config/blood-boiler"
printf '%s\n' '{"controller":"blood-boiler","aws_region":"us-west-2"}' \
  > "$HOME/.config/blood-boiler/remote.json"
ln -sfnT "$HOME/.local/blood-boiler/bin/blood" "$HOME/.local/bin/blood"
command -v blood
blood --version
```

Use `BLOOD_REMOTE=never blood ...` for a local invocation. Calling the real
compiler directly bypasses the shim. Setting `BLOOD_CONTROLLER` overrides the
file and uses the AWS CLI's normal region selection. `BLOOD_BOILER_HOST`
takes precedence over both. No shell function or agent instructions are needed.

## Uninstall

Restore the original compiler symlink before removing the shim.

```sh
ln -sfnT "$HOME/.blood/bin/blood" "$HOME/.local/bin/blood"
rm -f "$HOME/.config/blood-boiler/remote.json"
rm -f "$HOME/.local/blood-boiler/bin/blood"
command -v blood
blood --version
```

Installation and removal leave the original compiler, toolchain symlinks, AWS
deployment and caches alone.

## Build Blood from source

From the Blood Git checkout with the shim enabled, use the normal entry point.

```sh
stage="$(mktemp -d)"
BLOOD_REMOTE=always blood build --dev blood.drive.main -o "$stage/blood"
"$stage/blood" --version
BLOOD_STD_STORE=0 "$stage/blood" build --std-store "$stage/std-store"
```

For this entry in a Blood source tree on Linux x86-64, the wrapper resolves
the real compiler on each invocation. Rsync checks the compiler against a per-workspace
seed on NVMe under the workspace lease. It transfers a changed seed and runs it
with the checkout's `std/` and `BLOOD_STD_STORE=0`. Switching the local default
therefore switches the next self-build. The returned compiler is a separate
output. A remote self-build refuses to overwrite the current seed or wrapper.
Run subsequent stages using that executable directly. For projects outside
the Blood checkout, build the adjacent sealed store with the new compiler as
shown above. An older compiler's store can be incompatible even when the two
compilers report the same release version. Keep the original installation
until the staged pair passes a smoke test.

For a rebuild helper that extracts `git archive` into a **fresh temporary
directory**, create an index there before invoking the wrapper. This keeps
the build restricted to the exported revision. Do not stage an existing
working tree this way. For example, from the temporary source directory
where `current` and `stage` are absolute toolchain directories, use

```sh
git init -q
git add -f -- .
BLOOD_REAL="$current/blood" BLOOD_STD_STORE=0 BLOOD_CONTROLLER=blood-boiler \
  AWS_REGION=us-west-2 "$HOME/.local/blood-boiler/bin/blood" \
  build blood.drive.main -o "$stage/blood"
```

Keep the helper's remaining steps pointed at `"$stage/blood"`. Explicit
compiler paths bypass the wrapper and prevent recursion.

## Operation

The first line on stderr identifies local or remote execution. Cold starts,
workspace waits, worker readiness, source sync time and local fallback reasons
also appear on stderr. Compiler stdout stays available for JSON and pipelines.

Set `BLOOD_BOILER_TIMING=1` to include a time breakdown after a successful
upload. The total adds manifest preparation (Git file selection,
exclusion checks and rsync rules) and rsync (including SSH and checksums).
It excludes worker startup, workspace reservation, compiler upload and
compilation. For example, run
`BLOOD_BOILER_TIMING=1 blood check compiler/drive/`.

Use an AWS CLI v2 profile authorized to invoke the controller. The client needs Git,
rsync 3.1 or newer, a POSIX shell, and a signed-in Tailscale client authorized to
use Tailscale SSH as `builder`. The client works from a Git working tree with an
enclosing Blood workspace or package. Each client hostname, user and absolute
project directory gets a stable workspace ID. The server serializes submissions
to that workspace across sync, compilation and artifact download.

- `BLOOD_REMOTE=auto` uses a configured controller and can fall back locally on
  acquisition failure, tracked exclusions or compiler mismatch. An unset
  controller runs locally.
- `BLOOD_REMOTE=always` requires remote execution for supported invocations.
- `BLOOD_REMOTE=never` passes everything through to `BLOOD_REAL`.
- `BLOOD_BOILER_HOST` directly selects a trusted Tailscale peer, bypassing Lambda.
  `BLOOD_WORKER` and `BLOOD_BOILER_ROOT` override the remote worker path and
  filesystem root for testing.

Supported invocations include check, test, read-only lint, bench, profile and
single-file executable builds with explicit `-o`. On Linux x86_64, `run [--dev | --release] ENTRY -- ARGS...` with a qualified
workspace entry builds remotely and runs that executable locally with inherited
stdio, environment, arguments and working directory. The temporary filesystem must
allow execution, and the builder must be trusted to supply local executables.
Unsupported forms always stay local, including builds with client-specific
product settings such as `BLOOD_CPU`, `BLOOD_LTO`, `BLOOD_CC`, `TZ` or
`SOURCE_DATE_EPOCH`, custom standard stores, script runs, builds with implicit
output, flags that write other
artifacts, absolute source paths, explicit stores, frozen queries and source edits.
Use `never` for tests needing local credentials, services, machine-specific flags,
dependencies outside the workspace or fixtures in ignored paths. Executables are
for the worker target. Compiler streams and exit codes are passed through.
Absolute diagnostic paths may refer to the remote workspace. Before syncing
ordinary projects, the client compares the worker's compiler digest with
`sha256sum` of `BLOOD_REAL`. Deploy the current worker and client together.
The `reserve` operation requires a digest and renewable lease support.
The client never retries a submitted build locally.

Ctrl-C, TERM and HUP stop the transfer or SSH process group and request
cancellation of the named systemd scope. The wrapper renews its job directly
over Tailscale every 20 seconds during sync, build and fetch. After two failed
renewals it cancels the job. After 90 seconds without a renewal an abandoned
job is eligible for cleanup on a heartbeat or reservation. The unit has an
independent six-hour limit. A disconnected client cannot resume an interrupted job.

## Input boundary

Only use with a trusted builder and other trusted users of that builder.
`git ls-files` selects tracked files plus non-ignored untracked files, including
local edits. The wrapper converts these paths and their parent directories
to literal, root-relative rsync include rules. Rsync reads directly from the
checkout, checksums files and deletes stale or newly ignored paths on the
worker. Avoid editing files during transfer. Symlinks pointing outside the
checkout are skipped. A symlink with a non-UTF-8 name blocks remote execution
because the wrapper cannot verify its target. Common credential files,
Git internals and Blood stores are excluded. A tracked exclusion blocks remote
execution. Use Git ignore rules for untracked output and dependency directories
such as `target` and `node_modules`. Exclusions are a guardrail. Other tracked
secrets and arbitrary filenames can still reach the worker.
Review the tree before enabling automatic uploads. Only a successful build's
requested executable is copied back. The remote command receives a JSON file so
compiler arguments are never evaluated by a remote shell.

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
