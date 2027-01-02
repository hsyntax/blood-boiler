# Blood, Cargo and Go clients

The Blood, [Cargo](#rust-and-cargo) and [Go](#go) shims share a controller configuration. Install each shim separately.

## Install or update

From the repository root on Linux, install the [packaged client](../packaging/README.md#build-and-deploy).
Keep the original compiler at `~/.blood/bin/blood` or set `BLOOD_REAL` to its absolute path.

<details>
<summary>Need to build just the clients?</summary>

Install libcurl development headers with SigV4 support (`libcurl4-openssl-dev` on Ubuntu). Use the original compiler to avoid calling the shim recursively.

```sh
mkdir -p dist &&
  (cd wrapper && "${BLOOD_REAL:-$HOME/.blood/bin/blood}" pkg fetch &&
    "${BLOOD_REAL:-$HOME/.blood/bin/blood}" build --release wrapper.main -o ../dist/blood) &&
  install -m 0755 dist/blood dist/cargo &&
  install -m 0755 dist/blood dist/go
```

</details>

```sh
install -Dm755 dist/blood "$HOME/.local/blood-boiler/bin/blood"
```

**Updates stop here.** Deploy the controller with support for `reuse` before updating clients. Keep the worker and client on matching versions.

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
To verify the worker, run `BOILER_REMOTE=always blood check` in a trusted Blood project under Git and look for `Worker ready`.

## Controller access

The shims use [blood-aws v0.4.0](https://github.com/hsyntax/blood-aws/blob/v0.4.0/docs/credentials.md) and libcurl to invoke Lambda directly. The client needs `lambda:InvokeFunction` on the controller. Credentials stay on the client.

- `remote.json` supplies both the controller and its region. Setting `BLOOD_CONTROLLER` bypasses that file. In that case set `AWS_REGION` or `AWS_DEFAULT_REGION` (in that order). The SDK does not read the service region from an AWS profile. The SSO region is separate.
- The credential chain checks environment keys (including `AWS_SESSION_TOKEN` for temporary credentials), modern IAM Identity Center profiles, ECS task roles and EC2 instance roles in order.
- For SSO, use a profile with `sso_session`. Run `aws sso login` for the default profile, or set `AWS_PROFILE` and run `aws sso login --profile "$AWS_PROFILE"`. The SDK reads `~/.aws/config` or `AWS_CONFIG_FILE` and can renew the cached login under `~/.aws/sso/cache`. Sign in again if renewal fails.
- Shared credentials files, legacy inline SSO settings, `credential_process`, web identity and `source_profile` role chains are unsupported by the shims. Supply temporary environment credentials for those workflows.
- Only set `AWS_ENDPOINT_URL_LAMBDA` to a trusted origin. It receives signed requests and any session token. `AWS_IGNORE_CONFIGURED_ENDPOINT_URLS=true` disables the override.

`BLOOD_BOILER_HOST` bypasses the controller and AWS credential lookup entirely. Use it only for a trusted Tailscale peer.

### SSO latency

The Linux shims share temporary IAM Identity Center role credentials through the [user keyring](https://man7.org/linux/man-pages/man7/user-keyring.7.html). The first controller call after a miss performs the SSO exchange. Subsequent processes can reuse the result for up to five minutes. Reuse stops five minutes before the role expires. The cache is optional and falls back to the normal SDK exchange if the kernel denies access or the keyring is full.

Each new invocation still checks the CLI login. The cache key binds the profile, SSO endpoint, account, role and a digest of the current access token. Removing or rotating the login prevents subsequent lookups from using the old entry. The [kernel timeout](https://man7.org/linux/man-pages/man2/keyctl_set_timeout.2const.html) removes access to the entry independently of the CLI login. Processes running as the same Linux user can read it until then. Boiler writes no credentials to disk. The SDK can still refresh the CLI login as described above.

Set `BOILER_SSO_CACHE=0` to bypass both cache reads and writes. To compare timings, run the same command with and without the override using `BLOOD_BOILER_TIMING=1`. The controller time includes credential resolution.

## Operation

All three clients use `auto` by default. Set `BOILER_REMOTE` only to override that behavior.

Except for [Go routing preferences](#go), `auto` prefers a ready worker, even when the client is idle. An explicit `BLOOD_BOILER_HOST` always gets the first attempt. With a controller, the client asks Lambda to reuse a ready worker without launching one. If none is ready, Boiler checks [local capacity](#local-cpu-reservations). Insufficient local capacity can launch a worker. See the [exception for remote cleanup](#cargo-outputs-and-cleanup).

| Example | What happens |
| --- | --- |
| `blood test` | Reuse a ready worker or check local CPU and memory pressure. |
| `blood build --dev myapp.main -o /tmp/myapp` | Download the executable after a successful remote build. |
| `BOILER_REMOTE=always blood run myapp.main -- arg` | On Linux x86-64, build remotely and run locally with your environment and arguments. |
| `BOILER_REMOTE=always blood check` | Fail if the worker is unavailable. |
| `BOILER_REMOTE=never blood test` | Run locally, useful for tests that need local services, credentials or ignored fixtures. |

Blood’s read-only `lint`, `bench` and `profile` also support remote execution. Source edits, script runs,
Blood builds without `-o` and unsupported flags stay local even in `always` mode.
The shim never replays a submitted job locally.

When the synced Blood workspace or package root contains `package.lock`, the worker runs
`blood pkg fetch` there before each remote command. A successful fetch is silent.
A failure prints the fetch diagnostics and stops the job. The worker never updates
the lockfile or receives your local Git credentials. Use `BOILER_REMOTE=never`
for dependencies that require local access.

`BLOOD_OFFLINE=1` on the client or worker makes the worker use `pkg fetch --offline`.
This requires a warm package cache. The client still contacts the worker.

### Test artifacts

Remote tests can save seeds, traces, reports and profiles to the directory in `BOILER_ARTIFACT_DIR`. Boiler downloads them to `~/.cache/blood-boiler/artifacts/<job>` when the command finishes, prints the path and size, then removes them from the worker.

```rust
if let Ok(dir) = std::env::var("BOILER_ARTIFACT_DIR") {
    std::fs::write(format!("{dir}/seed.txt"), seed.to_string())?;
}
```

| `BOILER_ARTIFACTS` | When files are downloaded |
| --- | --- |
| `always` (default) | After every remote `test`, and Blood `bench` or `profile`, whether it passes or fails |
| `on-failure` | Only when the command fails |
| `never` | Never |

- There is no size limit. Press Ctrl-C to stop a large download. This cancels the job and discards its files.
- A failed download prints a warning and keeps the command's exit code. Files that arrived before the failure are kept and reported as incomplete.
- Only regular files are copied. Links and sockets stay behind, and a directory that held nothing else arrives empty.
- Interrupting a test or losing the connection while it runs discards its files. Use a timeout inside the test to keep them. A command that exits with status 255 also loses them, because SSH reports a lost connection the same way.
- Downloads are never deleted automatically. Remove old directories when you no longer need them.
- Boiler does not set the variable when a test runs locally. Go does not cache results of tests that read it, because each job gets a different directory.

### Local CPU reservations

When no worker is ready, a local build needs **at least two available logical CPUs** and enough room for its estimated demand. The defaults are starting estimates. They do not change local compiler settings or enforce CPU limits.

| Command | Estimated CPUs |
| --- | ---: |
| Blood `check` or `lint`, Cargo `check` or `clippy` | 2 |
| Cargo release `build` or `run` | 6 |
| Go single-package tests | 2 |
| Go with `-race` | 6 |
| Other supported builds, tests, runs, benchmarks and profiles | 4 |

Go uses an explicit `-p` when supplied. An explicit Cargo `-j` or `--jobs` replaces the estimate, followed by `CARGO_BUILD_JOBS` if the flag is absent. Blood uses `BLOOD_JOBS` when set. A one-job command reserves one CPU but still needs two available to start locally.

The client samples Linux CPU counters for at least 100 ms, accounting for CPU affinity and visible cgroup v2 quotas. Two half-idle CPUs count as one. Clients sharing `$HOME/.cache/blood-boiler/admission` check and reserve capacity under the same lock across worktrees. Each build holds a separate lock until it finishes. If the wrapper dies, the compiler can keep the lock until it exits. The next admission reclaims unlocked records.

For example, if six CPUs are free and a build reserves four, a simultaneous check can reserve two. A second four-CPU build requests a worker. If the first build is already using its four CPUs, the check can still use the two idle CPUs. Every half second the wrapper samples CPU time across the compiler process tree. It subtracts only the unused part of each reservation from idle capacity. Fresh usage counts toward this overlap only for matching CPU affinity and cgroup quota settings. If readings are missing or older than 1.5 seconds, the client charges the initial estimate in full.

Reservations grow immediately when usage exceeds the current claim by more than 0.05 CPU. Both active claims and learned estimates allow this margin before rounding up to avoid treating clock noise as an extra CPU. They drop by one CPU after four consecutive samples at least 1.25 CPUs below the current reservation, down to a minimum of one. A spike can still saturate the machine after placement. Boiler leaves running jobs in place.

When Linux reports memory stalls for at least 10% of the time on its ten-second average (PSI `some avg10`), the client requests a worker even with idle CPUs. The client checks the host and visible cgroup v2 ancestors. Each high reading starts or renews a shared 20-second cooldown. A missing pressure file alone does not trigger a launch.

For commands without explicit job settings, Boiler learns from successful local admissions with at least two usable CPU samples and a nonzero peak. After five such runs it uses the 90th percentile of the last 20 peaks, weighting the newest five twice. The learned estimate stays within 1–7 CPUs and cannot exceed the usable CPU count on a machine eligible for local builds. Each history file in `$HOME/.cache/blood-boiler/history` contains only CPU peaks. Its name hashes the workspace, tool, command and profile. Cargo also separates Rust compiler versions and checks for an existing target profile directory as a cache hint. Blood uses one history per profile regardless of cache state. Go separates toolchain versions, race detection and single-package commands from broader invocations. `run`, cleanup and preflight fallbacks do not train the predictor. Removing the history directory resets predictions.

For a local `cargo run` or `blood run` in `auto`, Boiler invokes the original command so the compiler controls how it launches the program. The reservation spans both compilation and program execution. The program can inherit the lock descriptor, and even an idle server holds at least one CPU in the budget until the command exits. Use `BOILER_REMOTE=never` to bypass reservations for a long-running local server.

If CPU capacity is unknown and memory pressure is clear, the command stays local. Inaccessible reservation storage also keeps the command local. Pre-submission fallback also favors completing the command and can exceed the budget. Boiler records fallback demand when possible. Explicit `never` and local-only commands bypass reservations.

### Per-run CPU and job limits

Remote builds default to seven compiler jobs and seven vCPUs. `BOILER_CPUS` caps CPU time for the whole build, including tests and child processes. Each limit accepts a single digit from 1 through 7.

| Example | Remote behavior |
| --- | --- |
| `BLOOD_JOBS=2 blood check` | Use two compiler workers. Keep the default CPU quota. |
| `BOILER_CPUS=3 blood test` | Limit the scope to three vCPUs and the compiler to three workers. |
| `CARGO_BUILD_JOBS=2 cargo build` | Use two Cargo build jobs. Keep the default CPU quota. |
| `BOILER_CPUS=3 go test -p 2 ./...` | Limit CPU time to three vCPUs and set `-p` and `GOMAXPROCS` to two. |
| `BOILER_CPUS=3 cargo build -j 6` | Limit both CPU time and build parallelism to three. |

Cargo's `-j` or `--jobs` takes precedence over `CARGO_BUILD_JOBS`. The worker caps each compiler's parallelism at `BOILER_CPUS`. Shared capacity can reduce the CPU time a build receives. See [worker limits](../docs/worker.md#build-limits).

Local fallback and downloaded programs use the client's resource limits. Out-of-range Cargo or Go job flags cause local execution.

<details>
<summary>Why did a command run locally?</summary>

Check stderr for the routing decision. It names the command, flag, config key or variable responsible. Diagnostics may show remote paths.

Set `BOILER_EXPLAIN=1` for more detail. Each shim invocation prints its command and mode, including commands started by a local launcher such as `cargo xtask`. Before contacting a worker, it also prints the reason and the names of variables set by `.cargo/config.toml`, forwarded, used only by the client, or left out. It never prints their values.

```sh
BOILER_EXPLAIN=1 BOILER_REMOTE=always cargo xtask integration
```

- **Configuration.** `BLOOD_BOILER_HOST` selects a trusted Tailscale peer directly. Otherwise `BLOOD_CONTROLLER` overrides the JSON file and uses the [environment region](#controller-access). Without a target, `auto` runs locally.
- **Project.** Use a Blood workspace or package in a Git working tree with rsync 3.1+, a POSIX shell and `sha256sum`. For ordinary builds, the local and deployed compiler digests must match.
- **Command.** Absolute source paths, explicit stores, `--frozen`, `--read-only-store`, extra output files and [client-specific settings](src/blood.blood) such as `BLOOD_CPU`, `BLOOD_CC`, `BLOOD_LTO`, `TZ` or `SOURCE_DATE_EPOCH` keep execution local. In Blood 0.0.30, `--frozen` blocks downloads but permits local cache writes. `--read-only-store` protects the compiler store. Builds and tests can still download pinned FFI archives into the shared package cache. See the [supported flags](src/blood.blood).
- **Worker.** In `auto`, acquisition failures, tracked exclusions and compiler mismatches can trigger fallback. For `run`, your temporary directory must allow execution.

</details>

<details>
<summary>Timing, concurrency and cancellation</summary>

`BLOOD_BOILER_TIMING=1 blood check` reports controller acquisition separately, including credential resolution and any polling. `Worker ready` includes acquisition, workspace reservation and toolchain checks. It also includes source synchronization. The timing detail shows Git manifest generation and which [sync path](#input-boundary) ran. For a comparison with earlier clients, add their separate `Worker ready` and `Source synced` times.

Commands queue through upload, execution and download for the same tool, hostname, user and absolute project path. Different worktrees can [build concurrently](../docs/worker.md#concurrency-and-storage).

Ctrl-C, TERM, HUP or two consecutive failed lease renewals trigger cancellation. Disconnected jobs cannot resume. The [worker lifetime limit](../docs/worker.md#shutdown-and-recovery) can interrupt active builds.

</details>

## Go

Use a stable Go release on Linux x86-64 and the [same controller configuration](#enable-for-shells-scripts-and-agents). Keep the original Go executable on PATH after the shim or set `GO_REAL` to its absolute path. The installed binary must be named `go`. From the repository root, run the following commands once. For updates repeat just the install step.

```sh
install -Dm755 dist/go "$HOME/.local/blood-boiler/bin/go"
ln -s "$HOME/.local/blood-boiler/bin/go" "$HOME/.local/bin/go"
go version
```

In a trusted module, verify the worker with `BOILER_REMOTE=always go test ./...`. The client asks the real Go tool for the effective version and settings in the current directory. The [worker](../docs/worker.md#go-toolchains-and-caches) installs the same version before source upload.

| Example | Behavior with a controller in `auto` |
| --- | --- |
| `go test ./...`, `go test -race ./pkg`, `go vet ./...` | Try local capacity first. Request a worker only if the client is busy. |
| `go test -race ./...` or `go build ./...` | Reuse a ready worker. Otherwise check local capacity before launching one. |
| `go build -buildvcs=false -o app ./cmd/app` | Download one executable to the requested destination on success. |

An explicit `BLOOD_BOILER_HOST` or `BOILER_REMOTE=always` overrides the local preference. The worker sets `-p` and `GOMAXPROCS` to the smaller of the requested `-p` (1–7) and `BOILER_CPUS`. Race detection requires CGO and a C compiler. Projects using native libraries need compatible headers and libraries on the worker.

- Use relative package arguments such as `.`, `./cmd/app` or `./...`. See the [flag list](../protocol/src/go.blood). File lists, extra output files, `go run`, `go generate`, module edits and unsupported flags use local Go.
- Go normally embeds repository metadata in executables. Boiler excludes Git metadata, so a single main package requires both `-buildvcs=false` and a file destination with `-o` for remote builds. In `auto`, omit the opt-out to keep normal local stamping. The output file and its parent directories must not be symlinks.
- The sync root is the directory containing the active `go.work` or `go.mod`. Workspace members and relative replacements must resolve within it. Keep manifests, checksum files and any vendor tree in the Git source selection. A job that changes these files fails and reports how to repeat it locally.
- Private module settings, custom proxies, compiler overrides, unsupported targets and external workspaces use local execution in `auto` and fail preflight in `always`. Boiler does not copy local credentials. Set `BOILER_REMOTE=never` for private dependencies or tests that rely on local services, environment variables or ignored fixtures.

To uninstall, remove the Go symlink you created and the installed copy in `~/.local/blood-boiler/bin/go`.

## Rust and Cargo

On Linux x86-64, keep the rustup proxies in `~/.cargo/bin` or set `CARGO_REAL` to the absolute path of the real Cargo proxy alongside `rustc`. Keep the installed filename `cargo`, since the wrapper uses the executable name to select the toolchain.

Use the [same controller configuration](#enable-for-shells-scripts-and-agents) and put `~/.local/bin` ahead of `~/.cargo/bin` on PATH. Run these commands from the repository root. The link command leaves an existing installation untouched.

```sh
install -Dm755 dist/cargo "$HOME/.local/blood-boiler/bin/cargo"
ln -s "$HOME/.local/blood-boiler/bin/cargo" "$HOME/.local/bin/cargo"
command -v cargo
cargo --version
```

To update, repeat the install command. To uninstall, remove the symlink you created and its target. See [Uninstall](#uninstall) for shared configuration cleanup.

The examples below describe remote execution unless marked local. Use `BOILER_REMOTE=always` to require a worker.

| Command | Behavior |
| --- | --- |
| `BOILER_REMOTE=always cargo check --workspace --locked` | Verify the deployment with a locked workspace. |
| `cargo test -p app -- --nocapture` | Run tests on the worker and stream output. Test arguments go to the worker. |
| `cargo build --release --features extra` | Download executable binaries into the workspace's `target/release`. Debug builds use `target/debug`. |
| `cargo build --locked --release -p app --target-dir out` | Build in the worker's usual cache and install executables in `./out/release` on the client. |
| `cargo +1.95.0 run -p app --bin server -- --port 8080` | Build one binary, then run it locally with the original arguments, working directory and environment. |
| `cargo clippy --workspace --all-targets -- -D warnings` | Install Clippy if needed and run it remotely. `--fix` stays local. |
| `cargo +nightly-2026-04-15 build --profile fast -j 4` | Use a dated nightly, a named Cargo profile and four build jobs. |
| `cargo clean --release --dry-run` | Preview removal of release artifacts on the worker. Omit `--dry-run` to remove them. |
| `BOILER_CACHE_STATS=1 cargo build --release` | Print cumulative sccache statistics for the worker on stderr. |
| `BOILER_REMOTE=never cargo test` | Use the local toolchain and local fixtures. |

The client uses local `cargo metadata --no-deps` to locate the workspace and select the binary for `run`. A single binary or a package's `default-run` works without `--bin`. The active rustup toolchain must target `x86_64-unknown-linux-gnu`. Stable releases, beta and nightly are supported, including project pins and leading `+toolchain` selectors. Prefer dated channels because rolling channels can differ between machines. The worker installs missing toolchains on first use. The full `rustc -vV` output must match before source upload. Downloaded programs need compatible system libraries on the client.

Use a committed, current `Cargo.lock` and `--locked` for reproducible builds. Changes the worker makes to a lockfile stay remote. Workers share [cached Rust compilations and registry downloads](../docs/worker.md#rust-compilation-cache) through S3. Each workspace has its own target directory on NVMe.

### Cargo outputs and cleanup

For `build`, `run`, `check`, `test` and `clippy`, the client accepts `--target-dir PATH` and `--target-dir=PATH`. Either flag overrides `CARGO_TARGET_DIR`. Relative paths start in the directory where you invoked Cargo, even inside a workspace member. Without an override, the destination is the workspace's `target` directory. Changing the destination preserves the worker's incremental cache.

Boiler downloads the top-level executables Cargo reports for binary targets and [matching debug bundles](#debug-a-downloaded-binary-offline) for profiles that use split debug information. It installs each file atomically under `debug` (dev or test), `release` (release or bench) or the custom profile name. `run` downloads and launches the selected binary locally. Libraries, dependency files, examples, test executables, build-script outputs and incremental state stay on the worker. `check` and `clippy` download nothing. `test` downloads only [files your tests save](#test-artifacts). Use `BOILER_REMOTE=never` when you need the full target tree.

With `--target-dir` or `CARGO_TARGET_DIR`, `cargo clean` runs locally. Boiler adds `CACHEDIR.TAG` to new target directories. If the target already exists without a tag, Boiler tags only newly created profile directories so later builds can skip them during source sync. Use a dedicated output directory and add it to `.gitignore`, especially if you reuse a pre-existing directory without a cache tag.

With a remote configured and no target override, `cargo clean` clears that workspace's remote target directory. In `auto`, it fails if no worker is ready. It never starts a worker just to clean or falls back to deleting local artifacts. Use `-p NAME`, `--release` or `--profile NAME` to narrow the cleanup. Shared caches and downloaded client binaries remain in place. Use `BOILER_REMOTE=never cargo clean` to remove local artifacts.

Use a relative `--manifest-path` within the workspace. The client forwards only validated values of `CARGO_BUILD_JOBS` and `RUST_TEST_THREADS` (1–7), `CARGO_INCREMENTAL` and `BOILER_CACHE_STATS` (0 or 1), `RUST_BACKTRACE` (0, 1 or full) and `CARGO_TERM_COLOR` (auto, always or never).

Unsupported commands and flags stay local, including `fmt`, `publish`, cross targets and custom message formats. Ignored lockfiles, external path dependencies, target directories set through Cargo configuration or `CARGO_BUILD_TARGET_DIR`, and detected client-specific compiler settings cause local fallback in `auto` for non-clean jobs and fail in `always`. Use `BOILER_REMOTE=never` for private registries, local configuration, custom linkers, unsupported native libraries or builds requiring Git metadata.

### Debug a downloaded binary offline

Remote `cargo build` and `cargo run` follow the selected workspace profile automatically. Tools that invoke the Cargo shim need no extra environment variables. This works in both `auto` and `always` modes. Local builds, including automatic fallback, use the original Cargo settings.

| Workspace profile | Remote download |
| --- | --- |
| `split-debuginfo = "unpacked"` or `"packed"` with debug information | Executable and matching `.dwp` bundle |
| Embedded debug information, stripped binaries or no debug information | Executable only |

Boiler reads the workspace root `Cargo.toml`, follows profile inheritance and applies supported overrides from the tracked `.cargo/config.toml`. It requests packed DWARF for remote split builds and downloads the bundle Cargo reports for each selected binary. The debug level stays unchanged. Use `debug = "full"` for workspace code to inspect local variables. Release builds still omit debug information by default.

For example, set this in the workspace root `Cargo.toml`.

```toml
[profile.dev]
split-debuginfo = "unpacked"
```

Use Rust 1.95 or newer and install GNU `readelf` (binutils) on the client for bundle verification. To debug a binary named `server`, start GDB from the workspace root so the relative source paths resolve.

```sh
cargo build --locked --bin server --target-dir out
gdb out/debug/server
```

Keep `server.dwp` beside `server` and use the checkout you built, including local edits. The worker can be offline. Failed transfers and mismatched debug IDs stop installation and execution.

Set `BOILER_DEBUG_SYMBOLS=0` to skip bundle downloads or `BOILER_DEBUG_SYMBOLS=1` to require a bundle even for an embedded profile. The latter fails if Cargo produces no bundle. Neither override changes where the build runs.

### Workspace Cargo configuration

Boiler automatically supports a Git-tracked `.cargo/config.toml` at the Cargo workspace root. The client reads the current file, including local edits, and writes supported settings into a temporary TOML file for each job. The worker reads it with `cargo --config`. The original file and comments stay out of the source upload.

For example, this configuration works with remote builds and tests.

```toml
[env]
APP_MODE = "development"
NATIVE_FLAGS = "-DVALUE=alpha -DOTHER=42"

[target.'cfg(target_arch = "x86_64")']
rustflags = ["-C", "target-cpu=x86-64-v3"]

[profile.dev]
debug = "line-tables-only"
incremental = false
```

- `[env]` accepts literal strings. The same defaults apply to the local program launched by `cargo run`. An environment variable with the same name must hold the identical value, as it does when `cargo run` or an `xtask` alias starts another Cargo command. A different value, a table such as `{ value = "bin", relative = true }`, or a value starting with `/`, `~/`, `./` or `../` requires local execution.
- The exact selector above and `[target.x86_64-unknown-linux-gnu]` accept a `rustflags` array of `-C target-cpu` options. Use separate arguments as shown or a single `"-Ctarget-cpu=x86-64-v3"` argument. Supported CPUs are `x86-64`, `x86-64-v2`, `x86-64-v3` and `x86-64-v4`. Choose a baseline supported wherever the code runs. Cargo matches the selectors and combines the flags in order. `native` and other compiler options require local execution.
- The `dev`, `test`, `release` and `bench` profiles accept `debug`, boolean `incremental` and `split-debuginfo` (`"off"`, `"packed"` or `"unpacked"`).
- Boiler reserves worker, toolchain and cache controls such as `HOME`, `PATH`, `CARGO_*`, `RUSTC_WRAPPER`, `BOILER_*` and `SCCACHE_*`. Registry, runner and linker configuration stays local.
- The local Cargo expands `[alias]` entries, so Boiler accepts and ignores them. An alias named `clippy` requires local execution.
- Cargo lets `CARGO_ENV_*`, `CARGO_PROFILE_*` and `CARGO_ALIAS_CLIPPY` environment variables override project settings. Any of them requires local execution, even without a matching entry in the file.

Any unsupported setting keeps the whole command local in `auto` and fails in `always`. The same applies to untracked or symlinked configs, `.cargo/config` and nested configs on the path to the workspace root. Remote clean validates the file, sends no config and never falls back to local deletion.

**Tracked settings reach the worker.** Boiler forwards `[env]` values regardless of whether their names look sensitive. Use `BOILER_REMOTE=never` for settings that must stay on your machine.

## Input boundary

**Use only trusted workers and collaborators.** Review files for secrets before enabling sync.
Exclusions cannot catch every secret.

| Direction | Files |
| --- | --- |
| To the worker | Tracked files with local edits, untracked files allowed by Git ignore rules and supported [workspace Cargo settings](#workspace-cargo-configuration) |
| Excluded | Git metadata, Blood stores, common credentials, absolute symlinks and links outside the checkout. Go excludes the requested output file. Cargo also excludes `target` directories, the active output directory, tagged cache directories, `.cargo/config` and `.cargo/config.toml`. |
| Back to your machine | Requested executables and selected Cargo debug files after successful builds, and [files saved by tests](#test-artifacts) |

A tracked file matching the [exclusion patterns](src/transport.blood) or a symlink with a non-UTF-8 name blocks remote execution.
Worker commands and rsync share a Tailscale SSH connection. OpenSSH keeps it for 20 seconds after the last channel closes. Each job still checks the destination with Tailscale. The socket name depends on the worker address, Tailscale node ID and node key. A replacement worker or rotated key gets a new connection.

The client uses `setsid` to start the shared SSH connection separately so cancelling one job leaves other channels running. Sharing across jobs requires a private, user-owned `/run/user/<uid>` directory (mode `0700`) and a successful `tailscale whois` lookup. Otherwise the client uses a temporary socket for this job, or separate connections if the temporary path is unsuitable. If the connection drops during reservation, the client cancels the matching job over a fresh connection before retrying once. After submission a lost reply triggers cancellation over a private connection, including for builds that return artifacts. The client never retries a submitted build.

Go and Rust toolchain checks share the reservation channel. The build request travels on stdin with the run command. Commands without downloads release the workspace on that same channel. Tests use one more channel to look for saved files. Builds that return artifacts keep the lease through the last download. Translated Cargo settings still use a separate transfer.

### Source synchronization

Boiler stores the last local fingerprint for each workspace under `~/.cache/blood-boiler/sources/`. This is a routing hint. Only a fresh comparison with the actual, reserved worker tree can skip rsync.

- **Reservation + rsync** runs when the hint is missing or the selected inputs changed. The worker reserves the workspace and verifies its compiler before starting the rsync server on the same SSH channel.
- **Fingerprint matched** skips rsync after both machines independently hash the same tree. The hash covers relative names, file contents, modes, symlink targets and modification times below the root. Cargo stamps changes on arrival, so it ignores modification times.
- **Fingerprint mismatch + rsync** repairs the mirror under the existing lease. Extra files, deleted files and worker-side edits all count as differences.

The Linux worker uses Bash for preflight. The fingerprint optimization uses Bash, GNU tar, sort and sha256sum to hash a stream in memory. The worker also uses find to enumerate its mirror. If hashing is unavailable, Boiler falls back to checksum-based rsync. No archive is stored. Avoid editing during sync.

## Uninstall

Restore the original compiler link first. This leaves the AWS deployment and caches intact.

```sh
ln -sfnT "${BLOOD_REAL:-$HOME/.blood/bin/blood}" "$HOME/.local/bin/blood"
rm -f "$HOME/.local/blood-boiler/bin/blood"
command -v blood
blood --version
```

Delete `~/.config/blood-boiler/remote.json` only when you no longer use any client.

## Build Blood from source

In a Linux x86-64 Blood checkout, the shim syncs the current compiler seed when it changes
and uses the checkout's `std/`. Build into a separate directory to protect the seed and shim.

```sh
stage="$(mktemp -d)"
BOILER_REMOTE=always blood build --dev blood.drive.main -o "$stage/blood"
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
BLOOD_REAL="$current/blood" BLOOD_STD_STORE=0 BOILER_REMOTE=always \
  "$HOME/.local/blood-boiler/bin/blood" build blood.drive.main -o "$stage/blood"
```

</details>

## Testing

<a id="offline-integration-test"></a>
<a id="linux-concurrency-and-cancellation-check"></a>
[Offline integration test](testing.md#offline-integration-test) · [Cargo loopback](testing.md#cargo-loopback-test) · [Go loopback](testing.md#go-loopback-test) · [Cache benchmark](testing.md#rust-cache-benchmark) · [Concurrency and cancellation](testing.md#linux-concurrency-and-cancellation-check)
