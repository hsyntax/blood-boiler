# Blood client

Use `blood` as usual. The shim sends supported commands to your worker and logs its choice on stderr.

## Install or update

From the repository root on Linux, install the [packaged client](../packaging/README.md#build-and-deploy).
Keep the original compiler at `~/.blood/bin/blood` or set `BLOOD_REAL` to its absolute path.

<details>
<summary>Need to build just the client?</summary>

Use the original compiler to avoid calling the shim recursively.

```sh
mkdir -p dist
(cd wrapper && "${BLOOD_REAL:-$HOME/.blood/bin/blood}" build --release wrapper.main -o ../dist/blood)
```

</details>

```sh
install -Dm755 dist/blood "$HOME/.local/blood-boiler/bin/blood"
```

**Updates stop here.** Keep the worker and client on matching versions.

## Enable for shells, scripts and agents

**First install only.** Review the [requirements](../README.md#requirements) and [upload rules](#input-boundary).
Any project can now upload source and incur AWS charges.

Put `~/.local/bin` first on `PATH` for each shell or agent. Only continue if `~/.local/bin/blood` is absent or a symlink to your compiler. Adjust the controller and region to match your deployment.

```sh
mkdir -p "$HOME/.local/bin" "$HOME/.config/blood-boiler"
printf '%s\n' '{"controller":"blood-boiler","aws_region":"us-east-1"}' \
  > "$HOME/.config/blood-boiler/remote.json"
ln -sfnT "$HOME/.local/blood-boiler/bin/blood" "$HOME/.local/bin/blood"
command -v blood
blood --version
```

`command -v blood` should point to `~/.local/bin/blood`. The version check runs locally.
To verify the worker, run `BLOOD_REMOTE=always blood check` in a trusted Blood project under Git and look for `Worker ready`.

## Operation

`BLOOD_REMOTE` defaults to `auto`. No prefix is needed.

| Example | What happens |
| --- | --- |
| `blood test` | Prefer the worker. Local fallback is possible before submission. |
| `blood build --dev myapp.main -o /tmp/myapp` | Download the executable after a successful remote build. |
| `blood run myapp.main -- arg` | On Linux x86-64, build remotely and run locally with your environment and arguments. |
| `BLOOD_REMOTE=always blood check` | Fail if the worker is unavailable. |
| `BLOOD_REMOTE=never blood test` | Run locally, useful for tests that need local services, credentials or ignored fixtures. |

Read-only `lint`, `bench` and `profile` also support remote execution. Source edits, script runs,
builds without `-o` and unsupported flags stay local even in `always` mode.
The shim never replays a submitted job locally.

<details>
<summary>Why did a command run locally?</summary>

Check stderr for the reason. Compiler stdout and exit codes pass through unchanged. Diagnostics may show remote paths.

- **Configuration.** `BLOOD_BOILER_HOST` selects a trusted Tailscale peer directly. Otherwise `BLOOD_CONTROLLER` overrides the JSON file and uses the AWS CLI region. Without a target, `auto` runs locally.
- **Project.** Use a Git working tree with an enclosing Blood workspace or package, Git, rsync 3.1+, a POSIX shell and `sha256sum`. For ordinary builds, the local and deployed compiler digests must match.
- **Command.** Absolute source paths, explicit stores, frozen queries, extra output files and [client-specific settings](src/main.blood) such as `BLOOD_CPU`, `BLOOD_CC`, `BLOOD_LTO`, `TZ` or `SOURCE_DATE_EPOCH` keep execution local. See the [supported flags](src/plan.blood).
- **Worker.** In `auto`, acquisition failures, tracked exclusions and compiler mismatches can trigger fallback. For `run`, your temporary directory must allow execution.

</details>

<details>
<summary>Timing, concurrency and cancellation</summary>

`BLOOD_BOILER_TIMING=1 blood check` splits source sync into Git file selection and rule preparation, then rsync including SSH and checksums. The total excludes worker startup, reservation, compiler transfer and compilation.

The hostname, user and absolute project path identify a workspace. Commands in one workspace queue through upload, execution and download. Different worktrees can [build concurrently](../docs/worker.md#concurrency-and-storage).

Ctrl-C, TERM and HUP request cancellation. The shim renews the job every 20 seconds and cancels after two failed renewals. After 90 seconds without renewal, the worker can reclaim the job. Disconnected jobs cannot resume. The six-hour limit can interrupt active builds.

</details>

## Input boundary

**Use only trusted workers and collaborators.** Review files for secrets before enabling sync.
Exclusions cannot catch every secret.

| Direction | Files |
| --- | --- |
| To the worker | Tracked files with local edits, plus untracked files allowed by Git ignore rules |
| Excluded | Git metadata, Blood stores, common credentials, absolute symlinks and links outside the checkout |
| Back to your machine | Only the requested executable from a successful build |

A tracked exclusion or a symlink with a non-UTF-8 name blocks remote execution.
Avoid editing during sync. [Rsync](src/transport.blood) compares checksums, sends changes and removes stale files from the worker.

## Uninstall

Restore the original compiler link first. This leaves the AWS deployment and caches intact.

```sh
ln -sfnT "${BLOOD_REAL:-$HOME/.blood/bin/blood}" "$HOME/.local/bin/blood"
rm -f "$HOME/.config/blood-boiler/remote.json"
rm -f "$HOME/.local/blood-boiler/bin/blood"
command -v blood
blood --version
```

## Build Blood from source

In a Linux x86-64 Blood checkout, the shim syncs the current compiler seed when it changes
and uses the checkout's `std/`. Build into a separate directory to protect the seed and shim.

```sh
stage="$(mktemp -d)"
BLOOD_REMOTE=always blood build --dev blood.drive.main -o "$stage/blood"
"$stage/blood" --version
BLOOD_STD_STORE=0 "$stage/blood" build --std-store "$stage/std-store"
```

Run subsequent stages with the staged compiler directly. Keep the original installation until
you've tested the new compiler and its matching sealed store. Even identical version strings can hide incompatible stores.

<details>
<summary>Building from a Git archive</summary>

Run this only in a **fresh temporary directory** containing the extracted revision.
Set `current` and `stage` to absolute toolchain directories. The index includes every file in the directory.

```sh
git init -q
git add -f -- .
BLOOD_REAL="$current/blood" BLOOD_STD_STORE=0 BLOOD_REMOTE=always \
  "$HOME/.local/blood-boiler/bin/blood" build blood.drive.main -o "$stage/blood"
```

</details>

## Testing

<a id="offline-integration-test"></a>
<a id="linux-concurrency-and-cancellation-check"></a>
[Offline integration test](testing.md#offline-integration-test) · [Linux concurrency and cancellation check](testing.md#linux-concurrency-and-cancellation-check)
