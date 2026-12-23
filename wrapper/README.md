# Blood client

Build from this directory with the original compiler. Put the resulting executable
in a different directory from the compiler and keep the compiler's installed
toolchain intact.

```sh
export BLOOD_REAL="$(command -v blood)"
mkdir -p "$HOME/.local/blood-builder/bin"
"$BLOOD_REAL" build wrapper.main -o "$HOME/.local/blood-builder/bin/blood"
export BLOOD_CONTROLLER=your-lambda-function-name
export AWS_REGION=us-east-1
export PATH="$HOME/.local/blood-builder/bin:$PATH"
```

Use an AWS CLI v2 profile authorized to invoke the controller. The client needs Git,
rsync 3.1 or newer, a POSIX shell, and a signed-in Tailscale client authorized to
use Tailscale SSH as `builder`. The client works from a Git working tree with an
enclosing Blood workspace or package. Each client hostname, user and absolute
project directory gets a stable workspace ID. The server serializes submissions
to that workspace across sync, compilation and artifact download.

- `BLOOD_REMOTE=auto` uses a configured controller and falls back locally on
  setup failures before the worker grants the workspace. An unset controller
  runs locally.
- `BLOOD_REMOTE=always` requires remote execution for supported invocations.
- `BLOOD_REMOTE=never` passes everything through to `BLOOD_REAL`.
- `BLOOD_BUILDER_HOST` directly selects a trusted Tailscale peer, bypassing Lambda.
  `BLOOD_WORKER` and `BLOOD_BUILDER_ROOT` override the remote worker path and
  filesystem root for testing.

Supported invocations include check, test, read-only lint, bench, profile and
single-file executable builds with explicit `-o`. On Linux x86_64, `run [--dev | --release] ENTRY -- ARGS...` with a qualified
workspace entry builds remotely and runs that executable locally with inherited
stdio, environment, arguments and working directory. The temporary filesystem must
allow execution, and the builder must be trusted to supply local executables.
Unsupported forms always stay local, including script runs, builds with implicit
output, flags that write other
artifacts, absolute source paths, explicit stores, frozen queries and source edits.
Use `never` for tests needing local credentials, services, machine-specific flags,
dependencies outside the workspace or fixtures in ignored paths. Executables are
for the worker target. Compiler streams and exit codes are passed through.
Absolute diagnostic paths may refer to the remote workspace. An interrupted SSH
connection can leave a job running until it finishes or the worker is recycled.
The client never retries a submitted build locally.

## Input boundary

Only use with a trusted builder and other trusted users of that builder.
`git ls-files` selects tracked files plus non-ignored untracked files, including
local edits. A temporary rsync mirror reuses local hard links where possible.
Rsync checksums the remote tree and deletes stale paths. Common credential files,
Git internals, Blood stores, target and node_modules are excluded. Exclusions are
a guardrail. Tracked secrets and arbitrary filenames can still reach the worker.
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
  export BLOOD_REAL="$(command -v blood)"
  sandbox="$(mktemp -d /tmp/blood-builder.XXXXXXXX)"
  trap 'rm -rf "$sandbox"' EXIT
  mkdir "$sandbox/bin" "$sandbox/server"
  git init -q "$sandbox/client"
  (cd worker && "$BLOOD_REAL" build --dev worker.main -o "$sandbox/worker")
  (cd wrapper && "$BLOOD_REAL" build --dev wrapper.main -o "$sandbox/bin/wrapper")
  (cd wrapper/loopback && "$BLOOD_REAL" build --dev loopback.main -o "$sandbox/bin/tailscale")
  ln -s tailscale "$sandbox/bin/aws"
  export PATH="$sandbox/bin:$PATH" BLOOD_WORKER="$sandbox/worker"
  export BLOOD_BUILDER_ROOT="$sandbox/server" BLOOD_CONTROLLER=local-test BLOOD_REMOTE=always
  unset BLOOD_BUILDER_HOST BLOOD_DB
  cd "$sandbox/client"
  echo 'Package { name: "probe" }' > package.blood
  echo 'namespace probe; pub fn main() -> u8 { 0 }' > main.blood
  touch .env untracked
  wrapper build --dev probe.main -o "$sandbox/result file"
  "$sandbox/result file"
  wrapper run probe.main -- "two words"
  set -- "$sandbox"/server/workspaces/*/src
  test -f "$1/untracked"
  test ! -e "$1"/.env
  rm untracked
  wrapper check
  test ! -e "$1"/untracked
  test -z "$(ls -A "$sandbox/server/jobs")"
)
```
