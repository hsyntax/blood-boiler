# Blood and Cargo clients

Use `blood` or [`cargo`](#rust-and-cargo) as usual. The shim sends supported commands to your worker and logs its choice on stderr.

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

Both clients use `BOILER_REMOTE`, falling back to `BLOOD_REMOTE` and then `auto`. No prefix is needed.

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

When the synced Blood workspace or package root contains `package.lock`, the worker runs
`blood pkg fetch` there before each remote command. A successful fetch is silent.
A failure prints the fetch diagnostics and stops the job. The worker never updates
the lockfile or receives your local Git credentials. Use `BLOOD_REMOTE=never`
for dependencies that require local access.

`BLOOD_OFFLINE=1` on the client or worker makes the worker use `pkg fetch --offline`.
This requires a warm package cache. The client still contacts the worker.

### Per-run CPU and job limits

The default remote build can use seven compiler jobs and up to seven vCPUs of CPU time. Set `BOILER_CPUS` to limit CPU time for the whole remote build scope, including tests and child processes. Each limit accepts a single digit from 1 through 7.

| Example | Remote behavior |
| --- | --- |
| `BLOOD_JOBS=2 blood check` | Use two compiler workers. Keep the default CPU quota. |
| `BOILER_CPUS=3 blood test` | Limit the scope to three vCPUs and the compiler to three workers. |
| `CARGO_BUILD_JOBS=2 cargo build` | Use two Cargo build jobs. Keep the default CPU quota. |
| `BOILER_CPUS=3 cargo build -j 6` | Limit both CPU time and build parallelism to three. |

Cargo's `-j` or `--jobs` takes precedence over `CARGO_BUILD_JOBS`. The worker caps either compiler's parallelism at `BOILER_CPUS`. The job settings alone leave the CPU quota unchanged. Shared capacity can reduce the CPU time a build receives. See [worker limits](../docs/worker.md#build-limits).

These limits apply to remote jobs. A local fallback or a downloaded program started by `run` executes under the client's own resource limits. Unsupported flags, including out-of-range Cargo job flags, still take the local route.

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

## Rust and Cargo

Install the Cargo shim separately on Linux x86-64. It shares the controller configuration and PATH setup above. Keep the rustup proxies in `~/.cargo/bin` or set `CARGO_REAL` to the absolute path of the real Cargo proxy alongside `rustc`. Keep the installed filename `cargo`, since the wrapper uses the executable name to select the toolchain.

From the repository root, after packaging and deploying the new worker, run the following with `~/.local/bin` ahead of `~/.cargo/bin` on PATH. The link command leaves an existing installation untouched.

```sh
install -Dm755 dist/cargo "$HOME/.local/blood-boiler/bin/cargo"
ln -s "$HOME/.local/blood-boiler/bin/cargo" "$HOME/.local/bin/cargo"
command -v cargo
cargo --version
```

To update, repeat the install command. To uninstall, remove the symlink you created and its target. Leave the shared configuration in place if you use the Blood client.

| Command | Behavior |
| --- | --- |
| `BOILER_REMOTE=always cargo check --workspace --locked` | Verify the deployment with a locked workspace. |
| `cargo test -p app -- --nocapture` | Run tests on the worker and stream output. Test arguments go to the worker. |
| `cargo build --release --features extra` | Download executable binaries into the workspace's `target/release`. Debug builds use `target/debug`. |
| `cargo +1.95.0 run -p app --bin server -- --port 8080` | Build one binary, then run it locally with the original arguments, working directory and environment. |
| `cargo clippy --workspace --all-targets -- -D warnings` | Install Clippy if needed and run it remotely. `--fix` stays local. |
| `cargo +nightly-2026-04-15 build --profile fast -j 4` | Use a dated nightly, a named Cargo profile and four build jobs. |
| `cargo clean --release --dry-run` | Preview removal of release artifacts on the worker. Omit `--dry-run` to remove them. |
| `BOILER_CACHE_STATS=1 cargo build --release` | Print sccache statistics for this job on stderr. |
| `BOILER_REMOTE=never cargo test` | Use the local toolchain and local fixtures. |

The client uses local `cargo metadata --no-deps` to locate the workspace and select the binary for `run`. A single binary or a package's `default-run` works without `--bin`. The active rustup toolchain must target `x86_64-unknown-linux-gnu`. Stable releases, beta and nightly are supported, including project pins and leading `+toolchain` selectors. Prefer dated channels because rolling channels can differ between machines. The worker installs missing toolchains on first use. The full `rustc -vV` output must match before source upload. Downloaded programs need compatible system libraries on the client.

Only Git-selected workspace files are sent. Cargo excludes `target` directories and credential files. Use a committed, current `Cargo.lock` and `--locked` for reproducible builds. Changes the worker makes to a lockfile stay remote. Workers share [cached Rust compilations and registry downloads](../docs/worker.md#rust-compilation-cache) through S3. Each workspace has its own target directory on NVMe.

With a remote configured, `cargo clean` clears that workspace's remote target directory. Use `-p NAME`, `--release` or `--profile NAME` to narrow the cleanup. A failed remote clean never triggers local cleanup. Shared caches and downloaded client binaries remain in place. Use `BOILER_REMOTE=never cargo clean` to remove local artifacts.

The client accepts relative `--manifest-path` values within the workspace, named profiles, and up to seven jobs. It forwards only validated values of `CARGO_BUILD_JOBS` and `RUST_TEST_THREADS` (1–7), `CARGO_INCREMENTAL` and `BOILER_CACHE_STATS` (0 or 1), `RUST_BACKTRACE` (0, 1 or full) and `CARGO_TERM_COLOR` (auto, always or never).

Unsupported commands and flags stay local, including `fmt`, `publish`, cross targets, clean with `--target-dir` and custom message formats. Workspace `.cargo/config` or `.cargo/config.toml`, ignored lockfiles, external path dependencies, custom target directories and detected client-specific compiler settings cause local fallback in `auto` for non-clean jobs and fail in `always`. Home-directory configuration, registry credentials and arbitrary environment variables are never forwarded. Use `BOILER_REMOTE=never` for private registries, local configuration, custom linkers, unsupported native libraries or builds requiring Git metadata.

## Input boundary

**Use only trusted workers and collaborators.** Review files for secrets before enabling sync.
Exclusions cannot catch every secret.

| Direction | Files |
| --- | --- |
| To the worker | Tracked files with local edits, plus untracked files allowed by Git ignore rules |
| Excluded | Git metadata, Blood stores, common credentials, absolute symlinks and links outside the checkout |
| Back to your machine | The requested Blood executable or selected Cargo binaries after successful builds |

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
